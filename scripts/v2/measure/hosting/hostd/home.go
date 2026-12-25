// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"context"
	"crypto/sha256"
	"encoding/base32"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type State string

const (
	Closed   State = "closed"
	Waking   State = "waking"
	Open     State = "open"
	Draining State = "draining"
)

const (
	// How long a teller has to end its jobs, which it bounds itself at 5 s.
	tellerStopWithin = 10 * time.Second
	// How long after a teller that failed the next is started.
	tellerAgainAfter = time.Second
	// How long after a home stopped taking connections its end is seen.
	endSeenWithin = time.Second
	// The exit of a program whose configuration a person has to change.
	exitRefused = 78
	// How long after cyfrd exited what it said is read. It is all in the pipe
	// by then, whose end comes at once unless something else holds it too.
	lastSaidWithin = time.Second
	// The longest path a Unix socket is bound at.
	maxSocketPath = 107
)

// errStopping is a request's for a home that no request opens any more.
var errStopping = errors.New("the node is stopping")

// Programs are what every home runs, and how long it has for it.
type Programs struct {
	Cyfrd, Teller string
	// The built Prism the homes serve, or empty.
	Prism     string
	Directory string
	// From a home's start until it is ready, and from its SIGTERM until it
	// has exited. A home that takes longer is killed.
	WakeWithin, DrainWithin time.Duration
	// Where the homes' processes write.
	Log *os.File
}

// Home is one home: its folders, and while it is not closed its processes.
type Home struct {
	ID, Host, Place string
	Users           Users
	programs        *Programs

	mu    sync.Mutex
	state State
	// The opening the state is of; nil while it is closed.
	opening *opening
	// No request opens it any more.
	held bool
	// The last activation and generation it said, and how its cyfrd last
	// ended, nil before it has.
	activation string
	generation uint64
	lastExit   *int
}

// An opening is a home's processes from its waking until it is closed again.
// One goroutine (live) takes it all the way.
type opening struct {
	// Closed when the home is ready, when it is to drain, and when every
	// process of it is gone.
	ready, drain, closed chan struct{}
	// Why it ended, unless it drained as it was told to. Set with the home's
	// state, before closed is.
	why error

	// These are read and written under the home's mu.
	cyfrd, teller *process
}

// NewHome is the closed home at host, its folders made when there are none.
// Its id is drawn from its hostname, so the folders are found again.
func NewHome(root, host string, users Users, programs *Programs) (*Home, error) {
	drawn := sha256.Sum256([]byte(host))
	id := strings.ToLower(base32.StdEncoding.EncodeToString(drawn[:10]))
	h := &Home{ID: id, Host: host, Place: filepath.Join(root, "homes", id), Users: users, programs: programs, state: Closed}
	if len(h.tellerSocket()) > maxSocketPath {
		return nil, fmt.Errorf("%s is longer than a socket's path may be", h.tellerSocket())
	}
	if err := h.makeFolders(); err != nil {
		return nil, fmt.Errorf("the folders of %s: %w", id, err)
	}
	return h, nil
}

func (h *Home) folder() string       { return filepath.Join(h.Place, "home") }
func (h *Home) tellerFolder() string { return filepath.Join(h.Place, "teller") }
func (h *Home) tellerSocket() string { return filepath.Join(h.Place, "run", "teller.sock") }
func (h *Home) httpSocket() string   { return filepath.Join(h.Place, "run", "http.sock") }

// makeFolders makes the three siblings: each user's own, which the other
// cannot read, and the one both put their sockets in, where neither takes
// the other's away.
func (h *Home) makeFolders() error {
	if err := os.MkdirAll(filepath.Dir(h.Place), 0o711); err != nil {
		return err
	}
	own := os.Geteuid()
	for _, folder := range []struct {
		path        string
		mode        fs.FileMode
		user, group int
	}{
		{h.Place, 0o711, own, os.Getegid()},
		{h.folder(), 0o700, int(h.Users.Cyfrd), int(h.Users.Group)},
		{h.tellerFolder(), 0o700, int(h.Users.Teller), int(h.Users.Group)},
		{filepath.Dir(h.httpSocket()), fs.ModeSticky | 0o770, own, int(h.Users.Group)},
	} {
		if err := os.Mkdir(folder.path, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
			return err
		}
		// Given away last: what is another user's is no longer root's to
		// change without a right it has no other use for.
		if err := os.Chown(folder.path, own, folder.group); err != nil {
			return err
		}
		if err := os.Chmod(folder.path, folder.mode); err != nil {
			return err
		}
		if err := os.Chown(folder.path, folder.user, folder.group); err != nil {
			return err
		}
	}
	return nil
}

func (h *Home) description() Description {
	return Description{
		Version: 1, HomeID: h.ID, Folder: h.folder(), Teller: h.tellerSocket(),
		Directory: h.programs.Directory, Prism: h.programs.Prism, StatusFD: statusFD,
		Listeners: Listeners{Home: Listener{Socket: h.httpSocket(), Hosts: []string{h.Host}}},
	}
}

// Open answers once the home is open, opening it when it is closed. One that
// is draining is waited for and then opened again.
func (h *Home) Open(ctx context.Context) error {
	_, err := h.open(ctx)
	return err
}

// open is Open, and answers the opening that was ready: never none without
// saying why. It may have ended since.
func (h *Home) open(ctx context.Context) (*opening, error) {
	for {
		h.mu.Lock()
		if h.state == Closed {
			if h.held {
				h.mu.Unlock()
				return nil, errStopping
			}
			h.opening = &opening{ready: make(chan struct{}), drain: make(chan struct{}), closed: make(chan struct{})}
			h.state = Waking
			go h.live(h.opening)
		}
		state, now := h.state, h.opening
		h.mu.Unlock()
		switch state {
		case Open:
			return now, nil
		case Waking:
			select {
			case <-now.ready:
				return now, nil
			case <-now.closed:
				// Ready, drained and closed before this looked: again.
				if now.why != nil {
					return nil, now.why
				}
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		case Draining:
			select {
			case <-now.closed:
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}
	}
}

// Close answers once the home is closed and no process of it is left. One
// that is waking is waited for first. An opening that did not end by
// draining cleanly is the error.
func (h *Home) Close(ctx context.Context) error {
	var last *opening // The one waited for, which may be over by the next look.
	for {
		h.mu.Lock()
		state, now := h.state, h.opening
		if state == Open {
			state, h.state = Draining, Draining
			close(now.drain)
		}
		h.mu.Unlock()
		switch state {
		case Closed:
			if last != nil {
				return last.why
			}
			return nil
		case Waking:
			last = now
			select {
			case <-now.ready:
			case <-now.closed:
				return now.why
			case <-ctx.Done():
				return ctx.Err()
			}
		case Draining:
			select {
			case <-now.closed:
				return now.why
			case <-ctx.Done():
				return ctx.Err()
			}
		}
	}
}

// Hold closes the home, and no request opens it again.
func (h *Home) Hold(ctx context.Context) error {
	h.mu.Lock()
	h.held = true
	h.mu.Unlock()
	return h.Close(ctx)
}

// Dial is a connection to the home, which is opened for it. A home that
// drained before it was reached is opened again; one that ended by itself
// is not, so no request keeps a home that cannot stay up starting.
func (h *Home) Dial(ctx context.Context) (net.Conn, error) {
	for {
		now, err := h.open(ctx)
		if err != nil {
			return nil, wakeError{err}
		}
		conn, err := new(net.Dialer).DialContext(ctx, "unix", h.httpSocket())
		if err == nil {
			return conn, nil
		}
		// It is draining, or it ended a moment ago and that is yet to be
		// seen. One that stays open and takes no connection is neither.
		var given <-chan time.Time
		if h.stateNow() == Open {
			given = time.After(endSeenWithin)
		}
		select {
		case <-now.closed:
		case <-given:
			return nil, err
		case <-ctx.Done():
			return nil, ctx.Err()
		}
		if now.why != nil {
			return nil, wakeError{now.why}
		}
	}
}

// live takes the home through one opening: from its start until no process
// of it is left.
func (h *Home) live(now *opening) {
	tellerStop, tellerStopped := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(tellerStopped)
		h.keepTeller(now, tellerStop)
	}()
	why := h.runCyfrd(now)
	close(tellerStop)
	<-tellerStopped

	h.mu.Lock()
	now.why = why
	h.state, h.opening = Closed, nil
	h.mu.Unlock()
	if why != nil {
		log.Printf("%s: %v", h.ID, why)
	}
	close(now.closed)
}

// runCyfrd starts the home's cyfrd and answers once it has exited: with
// nothing when it was told to drain and did.
func (h *Home) runCyfrd(now *opening) error {
	// What a home that was killed left would be in the next one's way.
	if err := os.Remove(h.httpSocket()); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	cyfrd, status, err := h.startCyfrd()
	if err != nil {
		return fmt.Errorf("cyfrd did not start: %w", err)
	}
	h.mu.Lock()
	now.cyfrd = cyfrd
	h.mu.Unlock()

	said, unread := make(chan Status), make(chan error, 1)
	go func() { unread <- statuses(status, said) }()
	take := func(status Status) {
		h.mu.Lock()
		defer h.mu.Unlock()
		switch status.T {
		case "ready":
			h.activation = status.Activation
			if h.state == Waking {
				h.state = Open
				close(now.ready)
			}
		case "exit":
			h.generation = status.Generation
		}
	}

	var late error
	waking := time.NewTimer(h.programs.WakeWithin)
	defer waking.Stop()
	var drained <-chan time.Time
	ready, drain, lines := now.ready, now.drain, (<-chan Status)(said)
	for running := true; running; {
		select {
		case status, more := <-lines:
			if more {
				take(status)
			} else {
				lines = nil
				// It says nothing any more, and may as well be gone. If it
				// is going, being told to changes nothing.
				if h.unheard() {
					cyfrd.terminate()
					drained = time.After(h.programs.DrainWithin)
				}
			}
		case <-ready:
			waking.Stop()
			ready = nil
		case <-waking.C:
			// Said and not yet read, it is ready all the same.
			if ready != nil && h.stateNow() == Waking {
				late = fmt.Errorf("it was not ready within %s", h.programs.WakeWithin)
				cyfrd.kill()
			}
		case <-drain:
			drain = nil
			cyfrd.terminate()
			drained = time.After(h.programs.DrainWithin)
		case <-drained:
			late = fmt.Errorf("it did not drain within %s", h.programs.DrainWithin)
			cyfrd.kill()
		case <-cyfrd.ended:
			running = false
		}
	}
	// The pipe's end comes with its own, or else at the deadline: a process it
	// left behind may hold the pipe for good. Refused only if it is closed.
	_ = status.SetReadDeadline(time.Now().Add(lastSaidWithin))
	for status := range said {
		take(status)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	h.lastExit, now.cyfrd = &cyfrd.code, nil
	h.state = Draining
	told := false
	select {
	case <-now.drain:
		told = true
	default:
	}
	switch unread := <-unread; {
	case late != nil:
		return late
	case errors.Is(unread, os.ErrDeadlineExceeded):
		return fmt.Errorf("cyfrd exited %d, and a process it left holds its status pipe", cyfrd.code)
	case unread != nil:
		return fmt.Errorf("%w, and cyfrd exited %d", unread, cyfrd.code)
	case !told || cyfrd.code != 0:
		return fmt.Errorf("cyfrd exited %d", cyfrd.code)
	}
	return nil
}

// unheard has the home drain, whose status pipe has ended, and is whether it
// was not told to already.
func (h *Home) unheard() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.state == Draining {
		return false
	}
	h.state = Draining
	return true
}

func (h *Home) stateNow() State {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.state
}

// startCyfrd starts cyfrd, and answers it and the reader's end of its status
// pipe. Every other end is the child's alone, and its user's: a home opens
// the descriptors it is given anew, which only their owner may.
func (h *Home) startCyfrd() (*process, *os.File, error) {
	description, err := h.description().pipe()
	if err != nil {
		return nil, nil, err
	}
	defer description.Close()
	null, err := os.Open(os.DevNull)
	if err != nil {
		return nil, nil, err
	}
	defer null.Close()
	status, said, err := os.Pipe()
	if err != nil {
		return nil, nil, err
	}
	defer said.Close()
	for _, pipe := range []*os.File{description, said} {
		if err := pipe.Chown(int(h.Users.Cyfrd), int(h.Users.Group)); err != nil {
			return nil, nil, errors.Join(err, status.Close())
		}
	}
	given := []*os.File{description, null, said}
	cyfrd, err := start(h.Users.Cyfrd, h.Users.Group, h.programs.Log, given,
		h.programs.Cyfrd, "serve", "--description", fmt.Sprintf("fd:%d", descriptionFD))
	if err != nil {
		status.Close()
		return nil, nil, err
	}
	return cyfrd, status, nil
}

// keepTeller keeps a teller beside the home until stop: one that ends for
// being idle is started again, cold.
func (h *Home) keepTeller(now *opening, stop <-chan struct{}) {
	for {
		teller, err := h.startTeller(now)
		if err != nil {
			log.Printf("%s: its teller did not start: %v", h.ID, err)
			return
		}
		select {
		case <-teller.ended:
		case <-stop:
			teller.end(tellerStopWithin)
		}
		h.mu.Lock()
		now.teller = nil
		h.mu.Unlock()
		select {
		case <-stop:
			return
		default:
		}
		if teller.code == 0 {
			continue
		}
		log.Printf("%s: its teller exited %d", h.ID, teller.code)
		if teller.code == exitRefused {
			return
		}
		select {
		case <-time.After(tellerAgainAfter):
		case <-stop:
			return
		}
	}
}

// startTeller starts a teller and writes it down as one step: a home is ready
// only once its teller answered it, so an open home's teller is never unseen.
func (h *Home) startTeller(now *opening) (*process, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	teller, err := start(h.Users.Teller, h.Users.Group, h.programs.Log, nil,
		h.programs.Teller, "--dir", h.tellerFolder(), "--socket", h.tellerSocket(), "--home-uid", fmt.Sprint(h.Users.Cyfrd))
	now.teller = teller
	return teller, err
}
