// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package fakehome stands in for cyfrd in the tests of cyfr-hostd. It reads
// contracts/vectors/host_control.json and holds whoever started it to all of
// it: a hand-off that is not the contract's ends it as cyfrd would end.
//
// A test's own program is the fake home when Main is the first thing it
// calls. It says it is busy while anybody is connected to it or it was told
// to work, and idle otherwise, and answers
//
//	/work, /rest[?next_wake=MS]  it is at work until it rests, and is due then
//	/hold?ms=N                   after a while
//	/end?why=WHY                 nothing: it ends as the contract has WHY
//	/shout                       nothing, and to its output its caller's body
//	an upgrade                   what it is sent, and a tally after its end
//	anything else                what it is and what it was sent, as Answer
//
// A file `fault` in the home's folder has it misbehave, each time, or once
// where the text begins with `once `:
//
//	end WHY  it ends as the contract has WHY, before it is ready
//	silent   it is never ready
//	unread   nor does it read its description
//	hoard    nor does what it leaves in `heir`, which holds the pipe of it
//	unwell   it is ready, and answers that it is not
//	crash    it is ready, and faults at once
//	garbled  it says what is no status line, once it is ready
//	mute     it closes its status pipe once it is ready, and goes on
//	deaf     it does not drain
//	child    it leaves a process of its group that holds its status pipe
//	heir     it leaves one of no group of its own, which is in `heir`
package fakehome

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/control/controltest"
)

// Answer is what the fake home says it is, and what it was sent.
type Answer struct {
	Home       string
	PID        int
	Activation string
	Generation int64
	UID, GID   int
	// Session and Group are its session's number and its process group's.
	Session, Group int
	Groups         []int
	// Status is its /proc/self/status, by name.
	Status map[string]string

	Method, Host, URI string
	Header            http.Header
	Body              string
}

const (
	// drainWithin is how long what was asked has to be answered.
	drainWithin = 10 * time.Second
	// lingers is how long what it leaves behind stays, if nobody ends it.
	lingers = "60"
)

type home struct {
	contract   *controltest.Contract
	told       description
	fault      string
	status     *os.File
	activation string
	generation int64
	server     http.Server

	mu     sync.Mutex
	open   int  // connections
	works  bool // by itself
	idle   bool // is what it said last
	silent bool // it says nothing any more
	due    *int64
}

// Main is the fake home where this process was started as one, and does
// nothing where it was not.
func Main() {
	if len(os.Args) < 2 || os.Args[1] != "serve" {
		return
	}
	contract, err := controltest.Beside()
	if err != nil {
		fmt.Fprintln(os.Stderr, "fakehome:", err)
		os.Exit(1)
	}
	why, err := (&home{contract: contract}).run()
	if err != nil {
		fmt.Fprintf(os.Stderr, "fakehome: %s: %v\n", why, err)
	}
	leave(contract.Code(why))
}

// leave ends the process at once. os.Exit has a program that was built to
// find races wait a second first, which cyfr-hostd would take for the home's.
func leave(code int) { syscall.Exit(code) }

// run is the home from its start to its end, and answers why it ended.
func (h *home) run() (why string, err error) {
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, unix.SIGTERM)
	if !slices.Equal(os.Args[1:], h.contract.Command) {
		return "usage", fmt.Errorf("it was started with %q", os.Args[1:])
	}
	if err := h.given(); err != nil {
		return "description_refused", err
	}
	if err := h.read(); err != nil {
		return "description_refused", err
	}
	for _, variable := range os.Environ() {
		name, value, _ := strings.Cut(variable, "=")
		if name != h.contract.RestoreBar.Name {
			return "description_refused", fmt.Errorf("its environment has a %s", name)
		}
		if barred(&value) {
			return "restore_barred", errors.New("a restore is under way")
		}
	}
	// Opened anew, as cyfrd does, which only the pipe's own user may.
	if h.status, err = os.OpenFile(fmt.Sprintf("/proc/self/fd/%d", h.told.StatusFD), os.O_WRONLY, 0); err != nil {
		return "description_refused", err
	}
	gone := make(chan struct{})
	// Whoever waits for the pipe has it open, which one that is mute has not.
	if h.fault != "mute" {
		go unheard(h.status, gone)
	}

	if why, ended := strings.CutPrefix(h.fault, "end "); ended {
		return why, nil
	}
	if h.fault == "silent" {
		select {
		case <-stop:
			return "stopped_before_open", nil
		case <-gone:
			return "supervisor_gone", nil
		}
	}
	if err := h.opens(); err != nil {
		return "corrupt", err
	}
	given := os.NewFile(uintptr(h.told.ListenerFD), "listener")
	listener, err := net.FileListener(given)
	if err != nil {
		return "description_refused", err
	}
	h.server.Handler = h
	served := make(chan error, 1)
	go func() { served <- h.server.Serve(&door{Listener: listener, home: h}) }()
	h.say(control.Line{Kind: control.Ready, Activation: h.activation})
	switch h.fault {
	case "crash":
		return "panicked", nil
	case "garbled":
		_, _ = h.status.WriteString("hello\n")
	case "mute":
		h.closeStatus()
	case "child", "heir":
		if err := leaves(h.status, h.told.Folder, h.fault == "heir"); err != nil {
			return "corrupt", err
		}
	case "deaf":
		stop = nil
		signal.Ignore(unix.SIGTERM)
	}
	h.stir(func() {})

	why = "drained"
	select {
	case <-stop:
	case <-gone:
		why = "supervisor_gone"
	case err := <-served:
		return "corrupt", err
	}
	within, done := context.WithTimeout(context.Background(), drainWithin)
	defer done()
	_ = h.server.Shutdown(within)
	h.mu.Lock()
	h.idle = true // It says nothing more of its work.
	due := h.due
	h.mu.Unlock()
	if h.contract.SaysExit(why) {
		h.say(control.Line{Kind: control.Exited, NextWake: due, Generation: h.generation})
	}
	return why, nil
}

// given fails unless the home was handed what the contract has, each what it
// is to be and the home's own, and nothing beside them.
func (h *home) given() error {
	is := h.contract.Descriptors
	pipes := map[uint64]int{}
	for fd, end := range map[int]int{is.Description: unix.O_RDONLY, is.Status: unix.O_WRONLY} {
		var about unix.Stat_t
		if err := unix.Fstat(fd, &about); err != nil || about.Mode&unix.S_IFMT != unix.S_IFIFO {
			return fmt.Errorf("descriptor %d is no pipe: %v", fd, err)
		}
		if about.Uid != uint32(os.Geteuid()) {
			return fmt.Errorf("descriptor %d is user %d's", fd, about.Uid)
		}
		if how, err := unix.FcntlInt(uintptr(fd), unix.F_GETFL, 0); err != nil || how&unix.O_ACCMODE != end {
			return fmt.Errorf("descriptor %d is not the end of a pipe it is to be", fd)
		}
		if other, twice := pipes[about.Ino]; twice {
			return fmt.Errorf("descriptors %d and %d are one pipe", fd, other)
		}
		pipes[about.Ino] = fd
	}
	for option, want := range map[int]int{unix.SO_DOMAIN: unix.AF_UNIX, unix.SO_TYPE: unix.SOCK_STREAM, unix.SO_ACCEPTCONN: 1} {
		if has, err := unix.GetsockoptInt(is.Listener, unix.SOL_SOCKET, option); err != nil || has != want {
			return fmt.Errorf("descriptor %d is no Unix stream socket that is listened at", is.Listener)
		}
	}
	at, err := unix.Getsockname(is.Listener)
	if err != nil {
		return err
	}
	if bound, ok := at.(*unix.SockaddrUnix); !ok || !filepath.IsAbs(bound.Name) {
		return fmt.Errorf("descriptor %d is of a socket that has no path from the root", is.Listener)
	}
	// What a program is started with is what does not close as it starts
	// another: Go opens nothing so.
	open, err := os.ReadDir("/proc/self/fd")
	if err != nil {
		return err
	}
	for _, one := range open {
		fd, _ := strconv.Atoi(one.Name())
		if flags, err := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0); fd > is.Status && err == nil && flags&unix.FD_CLOEXEC == 0 {
			to, _ := os.Readlink("/proc/self/fd/" + one.Name())
			return fmt.Errorf("it was handed descriptor %d, of %s, too", fd, to)
		}
	}
	return nil
}

// read reads the description to its end, and fails unless it is one and the
// folder it names is this user's alone.
func (h *home) read() error {
	is := h.contract.Descriptors
	pipe, err := os.Open(fmt.Sprintf("/proc/self/fd/%d", is.Description))
	if err != nil {
		return err
	}
	// It is planted beside the home and not in it, since where the home is is
	// what is not read: the socket's folder is all that is known by now.
	at, _ := unix.Getsockname(is.Listener)
	folder := filepath.Join(filepath.Dir(at.(*unix.SockaddrUnix).Name), "../home")
	switch h.plantedFault(filepath.Join(folder, "fault")); h.fault {
	case "hoard":
		if err := leaves(pipe, folder, true); err != nil {
			return err
		}
		select {}
	case "unread":
		select {}
	}
	text, err := io.ReadAll(io.LimitReader(pipe, int64(h.contract.Bounds.DescriptionBytes)+1))
	if err = errors.Join(err, pipe.Close()); err != nil {
		return err
	}
	if h.told, err = describes(h.contract, text, is.Description); err != nil {
		return err
	}
	if !h.told.Opens {
		return errors.New("its blobs are where no home of this release has them")
	}
	if h.told.ListenerFD != is.Listener || h.told.StatusFD != is.Status {
		return errors.New("it is not told of the descriptors it was handed")
	}
	var about unix.Stat_t
	if err := unix.Lstat(h.told.Folder, &about); err != nil {
		return err
	}
	if about.Uid != uint32(os.Geteuid()) || about.Mode != unix.S_IFDIR|0o700 {
		return fmt.Errorf("its folder has mode %o and is user %d's", about.Mode, about.Uid)
	}
	return nil
}

func (h *home) plantedFault(path string) {
	text, _ := os.ReadFile(path)
	fault, once := strings.CutPrefix(strings.TrimSpace(string(text)), "once ")
	if h.fault = fault; once {
		_ = os.Remove(path)
	}
}

// barred is whether a home may not open whose restore bar says value, or nil
// where there is none.
func barred(value *string) bool { return value != nil && *value != "" }

// letIn is whether a home that runs as the user home lets in the user uid.
func letIn(uid, home int) bool { return uid == 0 || uid == home }

// opens begins the home's next generation, one more than its last.
func (h *home) opens() error {
	counter := filepath.Join(h.told.Folder, "generation")
	last, _ := os.ReadFile(counter)
	h.generation, _ = strconv.ParseInt(string(last), 10, 64)
	h.generation++
	random, err := os.ReadFile("/proc/sys/kernel/random/uuid")
	if err != nil {
		return err
	}
	id := []byte(strings.TrimSpace(string(random)))
	id[14] = '7'
	h.activation = "act_" + string(id)
	return os.WriteFile(counter, []byte(strconv.FormatInt(h.generation, 10)), 0o600)
}

// leaves starts a process that is there when the home is gone, and holds one
// of its pipes: of the home's group, or of one of its own.
func leaves(held *os.File, folder string, group bool) error {
	left := exec.Command("/bin/sleep", lingers)
	left.ExtraFiles = []*os.File{held}
	left.SysProcAttr = &syscall.SysProcAttr{Setsid: group}
	if err := left.Start(); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(folder, "heir"), []byte(strconv.Itoa(left.Process.Pid)), 0o600)
}

// unheard closes gone once nobody reads the pipe any more.
func unheard(pipe *os.File, gone chan<- struct{}) {
	fds := []unix.PollFd{{Fd: int32(pipe.Fd())}}
	for {
		if n, _ := unix.Poll(fds, -1); n == 1 {
			close(gone)
			return
		}
	}
}

// say writes one line. It is called with mu, or before there is anybody else.
func (h *home) say(line control.Line) {
	if text, err := json.Marshal(line); err == nil && !h.silent {
		_, _ = h.status.Write(append(text, '\n'))
	}
}

func (h *home) closeStatus() {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.silent = true
	_ = h.status.Close()
	_ = unix.Close(h.told.StatusFD)
}

// stir says whether the home is at work after the change, where that is
// another thing than it said last.
func (h *home) stir(change func()) {
	h.mu.Lock()
	defer h.mu.Unlock()
	change()
	switch idle := h.open == 0 && !h.works; {
	case idle && !h.idle:
		h.say(control.Line{Kind: control.Idle, NextWake: h.due})
		h.idle = true
	case !idle && h.idle:
		h.say(control.Line{Kind: control.Busy})
		h.idle = false
	}
}

// door lets in whom the contract has the home let in, and as many.
type door struct {
	net.Listener
	home *home
}

func (d *door) Accept() (net.Conn, error) {
	for {
		conn, err := d.Listener.Accept()
		if err != nil {
			return nil, err
		}
		uid := -1
		if raw, err := conn.(*net.UnixConn).SyscallConn(); err == nil {
			_ = raw.Control(func(fd uintptr) {
				if peer, err := unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED); err == nil {
					uid = int(peer.Uid)
				}
			})
		}
		d.home.mu.Lock()
		// Everybody it lets in is one peer.
		held := letIn(uid, os.Geteuid()) && d.home.open < d.home.told.PeerConnections
		d.home.mu.Unlock()
		if !held {
			_ = conn.Close()
			continue
		}
		d.home.stir(func() { d.home.open++ })
		return &guest{UnixConn: conn.(*net.UnixConn), left: sync.OnceFunc(func() {
			d.home.stir(func() { d.home.open-- })
		})}, nil
	}
}

// guest is a connection that has its place until it is closed.
type guest struct {
	*net.UnixConn
	left func()
}

func (g *guest) Close() error {
	err := g.UnixConn.Close()
	g.left()
	return err
}

func (h *home) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	switch {
	case !h.isNamed(strings.ToLower(r.Host)):
		http.Error(w, "another host", http.StatusNotFound)
	case r.URL.Path == "/api/health/ready":
		if h.fault == "unwell" {
			w.WriteHeader(http.StatusServiceUnavailable)
		}
	case r.Header.Get("Upgrade") != "":
		h.upgrade(w, r)
	case r.URL.Path == "/work":
		h.stir(func() { h.works = true })
	case r.URL.Path == "/rest":
		h.stir(func() {
			h.works, h.due = false, nil
			if due, err := strconv.ParseInt(r.URL.Query().Get("next_wake"), 10, 64); err == nil {
				h.due = &due
			}
		})
	case r.URL.Path == "/shout":
		text, _ := io.ReadAll(r.Body)
		_, _ = os.Stdout.Write(text)
		_, _ = os.Stderr.Write(text)
	case r.URL.Path == "/end":
		leave(h.contract.Code(r.URL.Query().Get("why")))
	default:
		if wait, err := strconv.Atoi(r.URL.Query().Get("ms")); err == nil && r.URL.Path == "/hold" {
			time.Sleep(time.Duration(wait) * time.Millisecond)
		}
		h.answer(w, r)
	}
}

// isNamed is whether the home is the one that a request's Host names.
func (h *home) isNamed(host string) bool {
	name, port, found := strings.Cut(host, ":")
	_, err := strconv.ParseUint(port, 10, 16)
	return name == h.told.Host && (err == nil || !found)
}

func (h *home) answer(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(r.Body)
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	groups, _ := os.Getgroups()
	session, _ := unix.Getsid(0)
	status, _ := os.ReadFile("/proc/self/status")
	about := map[string]string{}
	for line := range strings.Lines(string(status)) {
		name, value, _ := strings.Cut(line, ":")
		about[name] = strings.TrimSpace(value)
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(Answer{
		Home: h.told.HomeID, PID: os.Getpid(), Activation: h.activation, Generation: h.generation,
		UID: os.Getuid(), GID: os.Getgid(), Session: session, Group: unix.Getpgrp(), Groups: groups, Status: about,
		Method: r.Method, Host: r.Host, URI: r.RequestURI, Header: r.Header, Body: string(body),
	})
}

// upgrade echoes until whoever is there says no more, and says then how much
// that was: so the two directions are seen to end one by one.
func (h *home) upgrade(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Connection", "Upgrade")
	w.Header().Set("Upgrade", r.Header.Get("Upgrade"))
	w.WriteHeader(http.StatusSwitchingProtocols)
	conn, sent, err := http.NewResponseController(w).Hijack()
	if err != nil {
		return
	}
	defer conn.Close()
	// It is the server's no more, which a home that drains closes itself.
	h.server.RegisterOnShutdown(func() { _ = conn.Close() })
	echoed, _ := io.Copy(conn, sent)
	_, _ = fmt.Fprintf(conn, "%d bytes", echoed)
}
