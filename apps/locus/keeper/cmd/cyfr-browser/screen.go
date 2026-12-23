// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	_ "embed"
	"errors"
	"fmt"
	"math"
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
	// bringWait is how long a screen that opens waits for its window to be at
	// the front, and for the older one's server to have taken what was typed.
	bringWait = time.Second
	// askWait is how long the window manager is given to do as it is asked
	// before it is asked again. While a menu or a list stands open it tries
	// for a second and gives up, so one asking never outlasts its turn.
	askWait = 1500 * time.Millisecond
	// pictureRate is how many pictures a second Chrome makes of a page that
	// moves, whatever the screen's size: as many as on the server's first.
	pictureRate = 60
)

// size is a width and a height in pixels.
type size struct{ width, height int }

// The screen takes the size of the view a person sees it in, within these:
// Chrome makes no window narrower than 500, so a smaller screen would cut its
// windows off. unwatched is its size while nobody sees it, which is what
// Aqua's pages and pictures are then.
var (
	smallest  = size{500, 400}
	largest   = size{1280, 900}
	unwatched = largest
)

// screenFor is the screen's size for a view of v: the view's own, or the
// nearest of its shape that the bounds hold, which the view then shows
// smaller or larger. A view of another shape than they hold shows it whole.
func screenFor(v size) size {
	width, height := float64(max(v.width, 1)), float64(max(v.height, 1))
	scale := min(1, float64(largest.width)/width, float64(largest.height)/height)
	scale = max(scale, float64(smallest.width)/width, float64(smallest.height)/height)
	return size{
		min(max(int(math.Round(width*scale)), smallest.width), largest.width),
		min(max(int(math.Round(height*scale)), smallest.height), largest.height),
	}
}

func (s size) String() string { return fmt.Sprintf("%dx%d", s.width, s.height) }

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
	// resize gives the screen, and the windows that fill it, another size, in
	// its turn among what is brought. It raises none, and leaves the keyboard
	// and every tab where they are.
	resize(ctx context.Context, to size) <-chan error
	// dial opens a connection to the screen's VNC server.
	dial() (net.Conn, error)
}

// screen is a running display.
type screen struct {
	// dir holds the server's VNC socket and what the driver and the window
	// manager tell each other.
	dir    string
	name   string
	server *process
	// manager is the window manager.
	manager *process
	// ended closes when the server or the window manager has.
	ended chan struct{}
	end   func()
	// now is the screen's size, and sized says that the driver gave it one
	// since the server started; only what has its turn touches them.
	now   size
	sized bool
	// mu guards how many callers of opening have not said they are done, and
	// last, which closes once the last turn was done.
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
	sizerPath   = "/usr/bin/xrandr"
	systemPath  = "PATH=/usr/bin:/bin"
	// output is what the server calls the one output it draws on.
	output = "VNC-0"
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
	s := &screen{dir: dir, ended: make(chan struct{}), now: unwatched}
	s.end = sync.OnceFunc(func() { close(s.ended) })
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
	server := exec.Command(serverPath, "-displayfd", "3", "-geometry", s.now.String(),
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
	for _, p := range []*process{s.server, s.manager} {
		go func() {
			<-p.exited
			s.end()
		}()
	}
	if err := s.waitFor(ctx, func() bool { _, err := os.Stat(s.tell()); return err == nil }); err != nil {
		return err
	}
	return s.place(ctx, s.now)
}

// place tells the window manager the screen's size, which was another, was, when
// its windows were last placed, and waits until each is where it belongs on it.
func (s *screen) place(ctx context.Context, was size) error {
	placed := filepath.Join(s.dir, "placed")
	_ = os.Remove(placed)
	// The window manager holds the pipe open, so nothing waits for a reader.
	pipe, err := os.OpenFile(s.tell(), os.O_WRONLY|unix.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer pipe.Close()
	if _, err := fmt.Fprintf(pipe, "SetEnv CYFR_WAS %d\nSetEnv CYFR_WIDTH %d\nSetEnv CYFR_HEIGHT %d\nSized\n",
		was.width, s.now.width, s.now.height); err != nil {
		return err
	}
	return s.waitFor(ctx, func() bool { _, err := os.Stat(placed); return err == nil })
}

// waitFor waits until done says so, ctx ends or the screen does.
func (s *screen) waitFor(ctx context.Context, done func() bool) error {
	tick := time.NewTicker(5 * time.Millisecond)
	defer tick.Stop()
	for !done() {
		select {
		case <-tick.C:
		case <-s.ended:
			return errors.New("it ended")
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

func (s *screen) socket() string { return filepath.Join(s.dir, "vnc") }

// tell is the pipe the window manager's FvwmCommandS reads commands from.
func (s *screen) tell() string { return filepath.Join(s.dir, "tellC") }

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
	return s.turn(func() error { return s.ask(ctx, how, activate) })
}

func (s *screen) resize(ctx context.Context, to size) <-chan error {
	return s.turn(func() error {
		if err := context.Cause(ctx); err != nil || s.now == to {
			return err
		}
		was := s.now
		if err := s.redraw(to); err != nil {
			return fmt.Errorf("its screen took no other size (%w)", err)
		}
		s.now = to
		within, cancel := context.WithTimeout(context.Background(), askWait)
		defer cancel()
		return s.place(within, was)
	})
}

// redraw gives the display, whose current size is s.now, the size to: a mode
// of its own on the server's one output, in place of the last. A viewer's
// own asking for a size is refused by the server, so this is the one way.
// The mode's clock says how often it is drawn, which is how often Chrome
// makes a picture.
func (s *screen) redraw(to size) error {
	mode := func(of size) string { return "cyfr-" + of.String() }
	w, h := strconv.Itoa(to.width), strconv.Itoa(to.height)
	megahertz := strconv.FormatFloat(float64(to.width*to.height*pictureRate)/1e6, 'f', 6, 64)
	steps := [][]string{
		{"--newmode", mode(to), megahertz, w, w, w, w, h, h, h, h},
		{"--addmode", output, mode(to)},
		{"--output", output, "--mode", mode(to)},
	}
	if s.sized {
		steps = append(steps, []string{"--delmode", output, mode(s.now)}, []string{"--rmmode", mode(s.now)})
	}
	for _, step := range steps {
		sizer := exec.Command(sizerPath, step...)
		sizer.Env = append(s.environment(), "DISPLAY="+s.name)
		if err := sizer.Run(); err != nil {
			return err
		}
	}
	s.sized = true
	return nil
}

// turn runs do after every turn before it, beside its caller, and says what
// came of it.
func (s *screen) turn(do func() error) <-chan error {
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
		done <- do()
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
		err := s.waitFor(asked, func() bool { _, err := os.Stat(note); return err != nil })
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
