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
	// bringWait bounds the wait for the window manager to take a window the
	// driver brings to the front.
	bringWait = time.Second
)

//go:embed screen/fvwm.conf
var managerConfig []byte

// display is what the browser asks of its screen.
type display interface {
	// acted notes that Aqua is about to press, or to open a window, so a
	// window that opens now opens behind the person's.
	acted()
	// bring raises the window activate has Chrome activate, and gives it the
	// keyboard too with front.
	bring(front bool, activate func() error) error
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
	ended    chan struct{}
	bringing sync.Mutex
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
	server := exec.Command("Xtigervnc", "-displayfd", "3", "-geometry", fmt.Sprintf("%dx%d", screenWidth, screenHeight),
		"-depth", "24", "-nolisten", "tcp", "-rfbport", "-1", "-rfbunixpath", s.socket(), "-rfbunixmode", "0600",
		"-SecurityTypes", "None", "-FrameRate", strconv.Itoa(screenRate), "-AcceptSetDesktopSize=0", "-SendPrimary=0", "-SetPrimary=0")
	server.ExtraFiles = []*os.File{number}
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
	manager := exec.Command("fvwm", "-f", config)
	manager.Env = append(os.Environ(), "DISPLAY="+s.name, "CYFR_SCREEN="+s.dir, "FVWM_USERDIR="+s.dir)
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

func (s *screen) acted() {
	_ = os.WriteFile(filepath.Join(s.dir, "acted"), nil, 0o600)
	now := time.Now()
	_ = os.Chtimes(filepath.Join(s.dir, "acted"), now, now)
}

func (s *screen) bring(front bool, activate func() error) error {
	s.bringing.Lock()
	defer s.bringing.Unlock()
	how := "Raise"
	if front {
		how = "Front"
	}
	// Written whole under another name first, so the window manager never
	// reads half of it.
	note := filepath.Join(s.dir, "bring")
	if err := os.WriteFile(note+".new", []byte(how+"\n"), 0o600); err != nil {
		return err
	}
	if err := os.Rename(note+".new", note); err != nil {
		return err
	}
	defer os.Remove(note)
	if err := activate(); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), bringWait)
	defer cancel()
	return waitFor(ctx, func() bool { _, err := os.Stat(note); return err != nil }, s.ended)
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
