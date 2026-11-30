// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"sync"
	"syscall"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/directchild"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
)

// DirectLauncher is the test build's keeper of runners, for a machine
// without the keeper: it isolates nothing. Each runner is a plain child of
// this process, as this process's own user, in a process group of its own
// with a temporary home, its control channel a socketpair on its file
// descriptor 3 and its relay another on 4, as the keeper hands them, and
// its standard error its log. A runner can read and signal this process and
// reach its network. It applies no memory bound, places every runner at
// once and answers every assign; it never asks a runner to give way. Its
// runner pool is a keeper's given no count of runners (Ask).
//
// It is compiled only with the directlaunch build tag: the shipped binary
// has none of it. The runner program the service names (RunnerCommand) runs
// as the path it was made with, the checkout's build of it; any other argv
// runs as it is.
type DirectLauncher struct {
	runner string
	// start starts one runner: startDirect, but in a test that holds a start
	// at its registration.
	start func(id string, argv []string, env map[string]string, forget func(*directSpawn)) (*directSpawn, error)

	mu    sync.Mutex
	seq   int
	live  map[*directSpawn]bool
	ended bool
}

// NewDirectLauncher runs runner where the service names the runner program.
func NewDirectLauncher(runner string) *DirectLauncher {
	return &DirectLauncher{runner: runner, start: startDirect, live: map[*directSpawn]bool{}}
}

// Place places every runner at once, with no memory bound.
func (d *DirectLauncher) Place(ctx context.Context, _ protocol.Request) (Placed, error) {
	if err := ctx.Err(); err != nil {
		return Placed{}, err
	}
	return Placed{}, nil
}

// Ask answers an assign, and the size of its runner pool: the count a
// keeper given no setting of it has (admission.DefaultRunners), or the
// image's range where that holds fewer, so a suite on the direct launcher
// runs as a person who sets nothing does and keeps no more idle runners
// than they would; nothing else is the direct launcher's.
func (d *DirectLauncher) Ask(ctx context.Context, req protocol.Request) (any, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	switch {
	case req.Type == protocol.TypeAssign:
		return protocol.NewAssigned(req.ID), nil
	case req.Type == protocol.TypePool && req.Pool == RunnerPool:
		size := min(admission.DefaultRunners, locusroles.Runtime.LastUID-locusroles.Runtime.FirstUID+1)
		return protocol.NewPoolReply(req.ID, req.Pool, size, size, 0), nil
	}
	return nil, &keeperclient.Refusal{Code: protocol.CodeUnavailable}
}

// Drop has nothing to free: no place is held.
func (d *DirectLauncher) Drop(string) {}

// Close ends every runner still running, killed now even when a release's
// grace was running, as the role ends, and returns once each has been
// reaped and its group signalled by its waiter: no runner of its writes
// anything after it.
//
// The wait has no timer of its own, and needs none: the kill goes to the
// runner's own pid too, which no change of group escapes, and the runner is
// told reaped at its reaping (directchild), before its streams are read to
// their ends, so Close never waits on a pipe another process holds. A runner
// stuck in the kernel, which no kill ends, is the one case left. No shipped
// binary compiles this (the directlaunch tag).
func (d *DirectLauncher) Close() {
	d.mu.Lock()
	d.ended = true
	live := make([]*directSpawn, 0, len(d.live))
	for s := range d.live {
		live = append(live, s)
	}
	d.mu.Unlock()
	for _, s := range live {
		s.kill()
	}
	for _, s := range live {
		<-s.child.Done()
	}
}

// Spawn starts req's runner and answers its handle; a runner that cannot be
// started is refused here, and so is one whose launcher has closed: before
// it starts, or while it started, when its runner is ended and reaped
// before the refusal, since Close did not see it.
func (d *DirectLauncher) Spawn(req protocol.Request) (Spawn, error) {
	argv := req.Argv
	if slices.Equal(argv, RunnerCommand) {
		argv = []string{d.runner}
	}
	if len(argv) == 0 {
		return nil, errors.New("runtime: a spawn names no program")
	}
	d.mu.Lock()
	if d.ended {
		d.mu.Unlock()
		return nil, errors.New("runtime: the direct launcher has ended")
	}
	d.seq++
	id := "direct-" + strconv.Itoa(d.seq)
	d.mu.Unlock()
	s, err := d.start(id, argv, req.Env, d.forget)
	if err != nil {
		return nil, err
	}
	d.mu.Lock()
	if d.ended {
		d.mu.Unlock()
		s.kill()
		<-s.child.Done()
		return nil, errors.New("runtime: the direct launcher has ended")
	}
	s.runner = req.Place
	d.live[s] = true
	d.mu.Unlock()
	return s, nil
}

// Pid is runner's process's pid while it runs: 0 for a runner this launcher
// runs no process of, and from the moment its process's exit is heard,
// before its reap (directchild.Child.Live).
func (d *DirectLauncher) Pid(runner string) int {
	if c := d.child(runner); c != nil {
		return c.Live()
	}
	return 0
}

// Signal sends sig to runner's process while it runs, and answers whether
// it was sent: never to a pid its reap gave back (directchild.Child.Signal).
func (d *DirectLauncher) Signal(runner string, sig syscall.Signal) bool {
	c := d.child(runner)
	return c != nil && c.Signal(sig)
}

// child is the child of the live spawn that runs runner, or nil.
func (d *DirectLauncher) child(runner string) *directchild.Child {
	d.mu.Lock()
	defer d.mu.Unlock()
	for s := range d.live {
		if s.runner == runner {
			return s.child
		}
	}
	return nil
}

func (d *DirectLauncher) forget(s *directSpawn) {
	d.mu.Lock()
	delete(d.live, s)
	d.mu.Unlock()
}

// directSpawn is one runner the direct launcher started. Its events come in
// the keeper client's order: spawned, attached, the streams' data, their
// ends, the exit, the release last.
type directSpawn struct {
	id     string
	runner string // the pool's runner it runs, its spawn's place
	child  *directchild.Child
	home   string
	forget func(*directSpawn)

	control, relay net.Conn
	stderr         *os.File
	writeMu        [2]sync.Mutex // the control's writes, the relay's

	mu          sync.Mutex
	cond        *sync.Cond
	events      []keeperclient.Event
	done        bool
	owed        int
	relayClosed bool // CloseRelay was asked: its end is not heard
	exited      bool
	releaseAsk  bool
	released    bool
}

// startDirect starts argv with env and nothing else of this process's.
func startDirect(id string, argv []string, env map[string]string, forget func(*directSpawn)) (*directSpawn, error) {
	controlParent, controlChild, err := socketpair()
	if err != nil {
		return nil, err
	}
	relayParent, relayChild, err := socketpair()
	if err != nil {
		controlParent.Close()
		controlChild.Close()
		return nil, err
	}
	// Its standard error is a pipe of the launcher's own, not exec's, which
	// Wait would close at the runner's reaping: so what the runner wrote
	// last is read to its end, after it.
	stderr, stderrChild, err := os.Pipe()
	if err != nil {
		for _, c := range []io.Closer{controlParent, controlChild, relayParent, relayChild} {
			c.Close()
		}
		return nil, err
	}
	home, err := os.MkdirTemp("", "cyfr-runner-")
	if err != nil {
		for _, c := range []io.Closer{controlParent, controlChild, relayParent, relayChild, stderr, stderrChild} {
			c.Close()
		}
		return nil, err
	}
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Env = []string{"HOME=" + home, "TMPDIR=" + home, "PATH=/usr/local/bin:/usr/bin:/bin"}
	for k, v := range env {
		cmd.Env = append(cmd.Env, k+"="+v)
	}
	cmd.Dir = home
	cmd.ExtraFiles = []*os.File{controlChild, relayChild}
	cmd.Stderr = stderrChild
	child, err := directchild.Start(cmd)
	controlChild.Close()
	relayChild.Close()
	stderrChild.Close()
	if err != nil {
		controlParent.Close()
		relayParent.Close()
		stderr.Close()
		os.RemoveAll(home)
		return nil, err
	}
	s := &directSpawn{id: id, child: child, home: home, forget: forget,
		control: controlParent, relay: relayParent, stderr: stderr}
	s.cond = sync.NewCond(&s.mu)
	s.push(keeperclient.Event{Kind: keeperclient.EventSpawned, SpawnID: id, PID: child.Pid()})
	s.push(keeperclient.Event{Kind: keeperclient.EventAttached, SpawnID: id})
	var readers sync.WaitGroup
	readers.Add(3)
	go s.read(&readers, child.Stream(controlParent), frame.StreamControl)
	go s.read(&readers, child.Stream(relayParent), frame.StreamRelay)
	go s.read(&readers, child.Stream(stderr), frame.StreamStderr)
	go s.wait(&readers)
	return s, nil
}

// socketpair is a connected pair of unix stream sockets: this process's end
// as a connection, and the child's as a file.
func socketpair() (net.Conn, *os.File, error) {
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	parentFile := os.NewFile(uintptr(fds[0]), "runner-parent")
	child := os.NewFile(uintptr(fds[1]), "runner-child")
	parent, err := net.FileConn(parentFile)
	parentFile.Close()
	if err != nil {
		child.Close()
		return nil, nil, err
	}
	return parent, child, nil
}

// read hands what r carries as data events of stream, one read at a time,
// each read again only once its owner took every event it owes, and its end
// as the stream's end.
func (s *directSpawn) read(readers *sync.WaitGroup, r io.Reader, stream byte) {
	defer readers.Done()
	buf := make([]byte, frame.MaxPayload)
	for {
		n, err := r.Read(buf)
		if n > 0 {
			s.mu.Lock()
			s.owed++
			s.pushLocked(keeperclient.Event{Kind: keeperclient.EventData, SpawnID: s.id, Stream: stream,
				Data: append([]byte(nil), buf[:n]...)})
			for s.owed > 0 && !s.done {
				s.cond.Wait()
			}
			s.mu.Unlock()
		}
		if err != nil {
			break
		}
	}
	s.mu.Lock()
	switch {
	case stream == frame.StreamControl:
		s.pushLocked(keeperclient.Event{Kind: keeperclient.EventControlClosed, SpawnID: s.id})
	case stream == frame.StreamRelay && !s.relayClosed:
		s.pushLocked(keeperclient.Event{Kind: keeperclient.EventRelayClosed, SpawnID: s.id})
	}
	s.mu.Unlock()
}

// wait hears the runner's end: once it is reaped, what was left of its
// group killed, its exit is told after its streams, its standard error
// among them, have been read to their ends or given up
// (directchild.PipeBound), and the release follows once it was asked.
func (s *directSpawn) wait(readers *sync.WaitGroup) {
	<-s.child.Done()
	readers.Wait()
	s.control.Close()
	s.relay.Close()
	s.stderr.Close()
	exit := s.child.Exit(s.id)
	s.mu.Lock()
	s.exited = true
	s.pushLocked(keeperclient.Event{Kind: keeperclient.EventExited, SpawnID: s.id, Exit: exit})
	if s.releaseAsk {
		s.releaseLocked()
	}
	s.mu.Unlock()
}

func (s *directSpawn) push(e keeperclient.Event) {
	s.mu.Lock()
	s.pushLocked(e)
	s.mu.Unlock()
}

func (s *directSpawn) pushLocked(e keeperclient.Event) {
	if s.done {
		return
	}
	s.events = append(s.events, e)
	s.cond.Broadcast()
}

// releaseLocked tells the release, last, and frees what the runner had.
func (s *directSpawn) releaseLocked() {
	if s.released {
		return
	}
	s.released = true
	s.pushLocked(keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: s.id})
	s.done = true
	s.cond.Broadcast()
	go func() {
		os.RemoveAll(s.home)
		s.forget(s)
	}()
}

func (s *directSpawn) String() string { return "direct spawn " + s.id }

// Format is String under every verb.
func (s *directSpawn) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, s.String()) }

func (s *directSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	stop := context.AfterFunc(ctx, func() {
		s.mu.Lock()
		s.cond.Broadcast()
		s.mu.Unlock()
	})
	defer stop()
	for len(s.events) == 0 {
		if s.done {
			return keeperclient.Event{}, keeperclient.ErrSpawnDone
		}
		if err := ctx.Err(); err != nil {
			return keeperclient.Event{}, err
		}
		s.cond.Wait()
	}
	e := s.events[0]
	s.events[0] = keeperclient.Event{}
	s.events = s.events[1:]
	return e, nil
}

func (s *directSpawn) Taken() {
	s.mu.Lock()
	if s.owed > 0 {
		s.owed--
	}
	s.cond.Broadcast()
	s.mu.Unlock()
}

// Write writes data to the control channel or the relay, within
// keeperclient.WriteBound: a stream already closed is refused before any of
// it is written, and a write that does not end within the bound fails.
func (s *directSpawn) Write(ctx context.Context, stream byte, data []byte) error {
	if len(data) == 0 {
		return nil
	}
	var conn net.Conn
	var closed error
	var lock *sync.Mutex
	switch stream {
	case frame.StreamControl:
		conn, closed, lock = s.control, keeperclient.ErrControlClosed, &s.writeMu[0]
	case frame.StreamRelay:
		conn, closed, lock = s.relay, keeperclient.ErrRelayClosed, &s.writeMu[1]
	default:
		return frame.ErrUnknownStream
	}
	s.mu.Lock()
	gone := s.exited || s.released || (stream == frame.StreamRelay && s.relayClosed)
	s.mu.Unlock()
	if gone {
		return closed
	}
	lock.Lock()
	defer lock.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	deadline := time.Now().Add(keeperclient.WriteBound)
	if d, ok := ctx.Deadline(); ok && d.Before(deadline) {
		deadline = d
	}
	_ = conn.SetWriteDeadline(deadline)
	_, err := conn.Write(data)
	switch {
	case errors.Is(err, net.ErrClosed):
		return closed
	case err != nil:
		// A write that fails ends the runner's channels, as the keeper's
		// client closes the connection a failed write met.
		s.control.Close()
		s.relay.Close()
	}
	return err
}

// CloseRelay ends the relay's write side: the runner reads its end, and the
// relay's own end is not heard.
func (s *directSpawn) CloseRelay() {
	s.mu.Lock()
	if s.relayClosed {
		s.mu.Unlock()
		return
	}
	s.relayClosed = true
	s.mu.Unlock()
	if u, ok := s.relay.(*net.UnixConn); ok {
		_ = u.CloseWrite()
	}
}

// Release ends the runner: a term signal to its group, then the kill once
// graceMs pass, or the kill at once; its release is told once it has
// exited. Nothing is signalled once the runner is reaped (directchild).
func (s *directSpawn) Release(graceMs int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.releaseAsk {
		return
	}
	s.releaseAsk = true
	if s.exited {
		s.releaseLocked()
		return
	}
	if graceMs <= 0 {
		s.child.Kill()
		return
	}
	s.child.Term(time.Duration(graceMs) * time.Millisecond)
}

// kill ends the runner now: a release asked with a grace has its kill
// brought forward, and one not yet asked is asked with none.
func (s *directSpawn) kill() {
	s.mu.Lock()
	if !s.releaseAsk {
		s.releaseAsk = true
		if s.exited {
			s.releaseLocked()
			s.mu.Unlock()
			return
		}
	}
	s.mu.Unlock()
	s.child.Kill()
}
