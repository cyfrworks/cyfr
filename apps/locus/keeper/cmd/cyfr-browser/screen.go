// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	_ "embed"
	"errors"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// The driver's Chrome is drawn on a screen of its own: TigerVNC's
// Xtigervnc, the display and the VNC server in one, and a window manager
// (screen/fvwm.conf). Neither listens on TCP. The server's sockets are
// files of the driver's own uid in the temporary folder of the browser's
// space, which nothing outside the space reaches, so the server asks for no
// password: the one way to it is the driver, which carries its bytes to the
// host (viewer.go).
//
// The window manager is there because a person cannot use Chrome's windows
// without one: a window a page opens has no title and no way to close it,
// a press on the page beneath buries it with no way back, and a dialog in a
// window of Aqua's takes the keyboard from the window the person types in.
const (
	screenWidth, screenHeight = 1280, 900
	// bringWait is how long a screen that opens waits for its window to be at
	// the front, and for the older one's server to have taken what was typed.
	bringWait = time.Second
	// askWait is how long the window manager is given to do as it is asked
	// before it is asked again. While a menu or a list stands open it tries
	// for a second and gives up, so one asking never outlasts its turn.
	askWait = 1500 * time.Millisecond
)

// placing is what the window manager does with a window that is brought:
// the words of its own that do it (screen/fvwm.conf).
type placing string

const (
	// front raises the window and gives it the keyboard, raised only raises
	// it, and behind leaves it where it is.
	front  placing = "Front"
	raised placing = "Raise"
	behind placing = "Nop"
)

//go:embed screen/fvwm.conf
var managerConfig []byte

// display is what the browser asks of its screen.
type display interface {
	// opening has windows that open from now on open behind the person's,
	// until every caller has called what it was answered.
	opening() func()
	// bring does what how says with the window activate has Chrome activate,
	// after what was brought before it, as soon as the window manager can. The
	// channel says when it is done, or why it will not be: activate failed, or
	// ctx ended first.
	bring(ctx context.Context, how placing, activate func() error) <-chan error
	// dial opens a connection to the screen's VNC server.
	dial() (net.Conn, error)
}

// screen is a running display.
type screen struct {
	// dir holds the server's VNC socket and what the driver and the window
	// manager tell each other.
	dir             string
	name            string
	server, manager *process
	// ended closes when the server or the window manager has.
	ended chan struct{}
	// mu guards how many callers of opening have not said they are done, and
	// last, which closes once the last window brought was seen to.
	mu       sync.Mutex
	openings int
	last     chan struct{}
}

// The server, the window manager and what that runs are the image's own, by
// their paths, and find nothing by the person's PATH, whose folders hold
// programs of theirs.
const (
	serverPath  = "/usr/bin/Xtigervnc"
	managerPath = "/usr/bin/fvwm"
	systemPath  = "PATH=/usr/bin:/bin"
)

// environment is all the screen's processes are told.
func (s *screen) environment() []string {
	return []string{systemPath, "HOME=" + s.dir, "TMPDIR=" + s.dir, "FVWM_USERDIR=" + s.dir, "CYFR_SCREEN=" + s.dir}
}

// process is a child of the driver's, in a process group of its own.
type process struct {
	cmd    *exec.Cmd
	exited chan struct{}
}

// start runs cmd with no standard streams, in a process group of its own,
// which keeps the terminal's hangup from it until the driver has closed it;
// the parent-death signal ends it with the driver.
func start(cmd *exec.Cmd) (*process, error) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL, Setpgid: true}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	p := &process{cmd: cmd, exited: make(chan struct{})}
	go func() {
		_ = cmd.Wait()
		close(p.exited)
	}()
	return p, nil
}

func (p *process) kill() {
	_ = unix.Kill(-p.cmd.Process.Pid, unix.SIGKILL)
	<-p.exited
}

// startScreen starts the server and, once it says its display's number,
// the window manager, and answers once that is ready for Chrome's windows.
func startScreen(ctx context.Context) (*screen, error) {
	dir, err := os.MkdirTemp("", "cyfr-screen-")
	if err != nil {
		return nil, err
	}
	s := &screen{dir: dir, ended: make(chan struct{})}
	if err := s.start(ctx); err != nil {
		s.close()
		return nil, fmt.Errorf("its screen did not start (%w)", err)
	}
	return s, nil
}

func (s *screen) start(ctx context.Context) error {
	numbers, number, err := os.Pipe()
	if err != nil {
		return err
	}
	defer numbers.Close()
	server := exec.Command(serverPath, "-displayfd", "3", "-geometry", fmt.Sprintf("%dx%d", screenWidth, screenHeight),
		"-depth", "24", "-nolisten", "tcp", "-rfbport", "-1", "-rfbunixpath", s.socket(), "-rfbunixmode", "0600",
		"-SecurityTypes", "None", "-FrameRate", strconv.Itoa(screenRate), "-AcceptSetDesktopSize=0", "-SendPrimary=0", "-SetPrimary=0")
	server.ExtraFiles = []*os.File{number}
	server.Env = s.environment()
	s.server, err = start(server)
	number.Close()
	if err != nil {
		return err
	}
	if deadline, ok := ctx.Deadline(); ok {
		_ = numbers.SetReadDeadline(deadline)
	}
	said := make([]byte, 16)
	n, err := numbers.Read(said)
	if err != nil {
		return errors.New("the display did not say its number")
	}
	display, err := strconv.Atoi(strings.TrimSpace(string(said[:n])))
	if err != nil {
		return errors.New("the display said no number")
	}
	s.name = ":" + strconv.Itoa(display)
	config := filepath.Join(s.dir, "fvwm.conf")
	if err := os.WriteFile(config, managerConfig, 0o600); err != nil {
		return err
	}
	manager := exec.Command(managerPath, "-f", config)
	manager.Env = append(s.environment(), "DISPLAY="+s.name)
	if s.manager, err = start(manager); err != nil {
		return err
	}
	go func() {
		select {
		case <-s.server.exited:
		case <-s.manager.exited:
		}
		close(s.ended)
	}()
	return waitFor(ctx, func() bool { _, err := os.Stat(filepath.Join(s.dir, "ready")); return err == nil }, s.ended)
}

// waitFor waits until done says so, ctx ends or ended closes.
func waitFor(ctx context.Context, done func() bool, ended <-chan struct{}) error {
	tick := time.NewTicker(5 * time.Millisecond)
	defer tick.Stop()
	for !done() {
		select {
		case <-tick.C:
		case <-ended:
			return errors.New("it ended")
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

func (s *screen) socket() string { return filepath.Join(s.dir, "vnc") }

func (s *screen) opening() func() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.openings++; s.openings == 1 {
		_ = os.WriteFile(filepath.Join(s.dir, "opening"), nil, 0o600)
	}
	return sync.OnceFunc(func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if s.openings--; s.openings == 0 {
			_ = os.Remove(filepath.Join(s.dir, "opening"))
		}
	})
}

func (s *screen) bring(ctx context.Context, how placing, activate func() error) <-chan error {
	s.mu.Lock()
	before, seen := s.last, make(chan struct{})
	s.last = seen
	s.mu.Unlock()
	done := make(chan error, 1)
	go func() {
		defer close(seen)
		if before != nil {
			<-before
		}
		done <- s.ask(ctx, how, activate)
	}()
	return done
}

// ask leaves the window manager a note of what is to be done with the window
// that next asks to be active, and has that window ask, until the note is
// taken. An asking the window manager gave up on is heard no more, so the
// next window's note is never taken for this one.
func (s *screen) ask(ctx context.Context, how placing, activate func() error) error {
	note := filepath.Join(s.dir, "bring")
	defer os.Remove(note)
	for {
		if err := context.Cause(ctx); err != nil {
			return err
		}
		// Written whole under another name first, so the window manager never
		// reads half of it.
		if err := os.WriteFile(note+".new", []byte(string(how)+"\n"), 0o600); err != nil {
			return err
		}
		if err := os.Rename(note+".new", note); err != nil {
			return err
		}
		if err := activate(); err != nil {
			return err
		}
		asked, cancel := context.WithTimeout(context.Background(), askWait)
		err := waitFor(asked, func() bool { _, err := os.Stat(note); return err != nil }, s.ended)
		cancel()
		if !errors.Is(err, context.DeadlineExceeded) {
			return err
		}
	}
}

func (s *screen) dial() (net.Conn, error) { return net.Dial("unix", s.socket()) }

// close ends the window manager and the server, which removes its display's
// own files on a TERM, and removes the screen's folder.
func (s *screen) close() {
	if s.manager != nil {
		s.manager.kill()
	}
	if s.server != nil {
		_ = s.server.cmd.Process.Signal(unix.SIGTERM)
		select {
		case <-s.server.exited:
		case <-time.After(closeWait):
			s.server.kill()
		}
	}
	_ = os.RemoveAll(s.dir)
}
