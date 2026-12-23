// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	_ "embed"
	"errors"
	"fmt"
	"maps"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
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
	// tellWait is how long the window manager is given to do as it is told
	// before it is told again: while a menu or a list stands open it tries for
	// a second and gives up.
	tellWait = 1500 * time.Millisecond
	// findWait is how long a window is looked for once the window manager has
	// said which stand.
	findWait = 3 * time.Second
	// endWait is how long the server has to end before it is asked again.
	endWait = 100 * time.Millisecond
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
	// it, behind leaves it where it is, and filling leaves it there and has it
	// fill the screen, which Chrome's first window opens too small for.
	front   placing = "Front"
	raised  placing = "Raise"
	behind  placing = "Nop"
	filling placing = "Fill"
)

//go:embed screen/fvwm.conf
var managerConfig []byte

// display is what the browser asks of its screen.
type display interface {
	// opening has windows that open from now on open behind the person's,
	// until every caller has called what it was answered.
	opening() func()
	// bring has the window t is in show t, and does with it what how says,
	// after what was brought before it, as soon as the window manager can. The
	// channel says when it is done, or why it will not be: Chrome refused, no
	// such window came, or ctx ended first.
	bring(ctx context.Context, how placing, t tab) <-chan error
	// resize gives the screen, and the windows that fill it, another size, in
	// its turn among what is brought. It raises none, and leaves the keyboard
	// and every tab where they are.
	resize(ctx context.Context, to size) <-chan error
	// dial opens a connection to the screen's VNC server.
	dial() (net.Conn, error)
}

// tab is a page of Chrome's, as Chrome knows it.
type tab interface {
	// activate has Chrome show it in its window.
	activate(ctx context.Context) error
	// stands is Chrome's number of the window it is in, and how far from the
	// screen's left that begins.
	stands(ctx context.Context) (window int64, left int, err error)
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
	// numbers is the display's own number of each of Chrome's windows found so
	// far, by Chrome's; only what has its turn touches it.
	numbers map[int64]string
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

// end asks the process to end, and kills it when it has not within closeWait.
// It asks again every endWait: the server acts on a TERM that comes just as it
// falls asleep only once something else wakes it.
func (p *process) end() {
	late := time.After(closeWait)
	for {
		_ = p.cmd.Process.Signal(unix.SIGTERM)
		select {
		case <-p.exited:
			return
		case <-time.After(endWait):
		case <-late:
			p.kill()
			return
		}
	}
}

// startScreen starts the server and, once it says its display's number,
// the window manager, and answers once that is ready for Chrome's windows.
func startScreen(ctx context.Context) (*screen, error) {
	dir, err := os.MkdirTemp("", "cyfr-screen-")
	if err != nil {
		return nil, err
	}
	s := &screen{dir: dir, ended: make(chan struct{}), now: unwatched, numbers: map[int64]string{}}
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
	if err := s.waitFor(ctx, func() bool { return there(s.pipe()) }); err != nil {
		return err
	}
	return s.place(ctx, s.now)
}

// place tells the window manager the screen's size, which was another, was, when
// its windows were last placed, and answers once each is where it belongs on it.
func (s *screen) place(ctx context.Context, was size) error {
	return s.tell(ctx, fmt.Sprintf("SetEnv CYFR_WAS %d", was.width), fmt.Sprintf("SetEnv CYFR_WIDTH %d", s.now.width),
		fmt.Sprintf("SetEnv CYFR_HEIGHT %d", s.now.height), "Sized")
}

// tell has the window manager do each of commands, in order, and answers once
// it has. It is told again until it does, and once ctx ends it does none of
// them, or has begun and does them all.
func (s *screen) tell(ctx context.Context, commands ...string) error {
	note, taken := filepath.Join(s.dir, "note"), filepath.Join(s.dir, "taken")
	commands = append(commands, "PipeRead 'rm $[CYFR_SCREEN]/taken'", "")
	// Written whole under another name first, so the window manager never
	// reads half of it.
	if err := os.WriteFile(note+".new", []byte(strings.Join(commands, "\n")), 0o600); err != nil {
		return err
	}
	if err := os.Rename(note+".new", note); err != nil {
		return err
	}
	done := func() bool { return !there(note) && !there(taken) }
	for {
		if err := s.say("Told"); err != nil {
			return err
		}
		asked, cancel := context.WithTimeout(ctx, tellWait)
		err := s.waitFor(asked, done)
		cancel()
		if err == nil || !errors.Is(err, context.DeadlineExceeded) && ctx.Err() == nil {
			return err
		}
		if ctx.Err() != nil {
			if os.Remove(note) == nil {
				return context.Cause(ctx)
			}
			return s.waitFor(context.Background(), done)
		}
	}
}

// say writes one command to the window manager, which holds the pipe open, so
// nothing waits for a reader.
func (s *screen) say(command string) error {
	pipe, err := os.OpenFile(s.pipe(), os.O_WRONLY|unix.O_NONBLOCK, 0)
	if err != nil {
		return err
	}
	defer pipe.Close()
	_, err = fmt.Fprintln(pipe, command)
	return err
}

func there(path string) bool {
	_, err := os.Stat(path)
	return err == nil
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

// pipe is where the window manager's FvwmCommandS reads commands.
func (s *screen) pipe() string { return filepath.Join(s.dir, "tellC") }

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

func (s *screen) bring(ctx context.Context, how placing, t tab) <-chan error {
	return s.turn(func() error {
		if err := context.Cause(ctx); err != nil {
			return err
		}
		if err := t.activate(ctx); err != nil {
			return err
		}
		number, err := s.numberOf(ctx, t)
		if err != nil {
			return err
		}
		return s.tell(ctx, "WindowId "+number+" "+string(how))
	})
}

// numberOf is the display's number of the window t is in. Neither Chrome nor
// the display says which of its windows is which of the other's, so one not
// known yet is found by moving it: each window not known is moved left by a
// few pixels, to where none of them stood or goes, and Chrome is asked where
// t's went, before all go back. A window that is still opening stands on no
// list, so it is looked for again, for findWait.
func (s *screen) numberOf(ctx context.Context, t tab) (string, error) {
	tick := time.NewTicker(20 * time.Millisecond)
	defer tick.Stop()
	var until time.Time
	for {
		window, _, err := t.stands(ctx)
		if err != nil {
			return "", err
		}
		if s.numbers[window] == "" {
			if err := s.find(ctx, t, window); err != nil {
				return "", err
			}
		}
		if number := s.numbers[window]; number != "" {
			return number, nil
		}
		if until.IsZero() {
			until = time.Now().Add(findWait)
		} else if time.Now().After(until) {
			return "", errors.New("the window manager has no window that is Chrome's")
		}
		select {
		case <-tick.C:
		case <-ctx.Done():
			return "", context.Cause(ctx)
		}
	}
}

// find looks once for the display's number of Chrome's window, which t is in,
// and forgets the windows that are gone.
func (s *screen) find(ctx context.Context, t tab, window int64) error {
	standing := filepath.Join(s.dir, "standing")
	_ = os.Remove(standing)
	if err := s.tell(ctx, "Standing"); err != nil {
		return err
	}
	said, err := os.ReadFile(standing)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	} else if err != nil {
		return err
	}
	at := map[string]int{}
	for line := range strings.Lines(string(said)) {
		var number string
		var left int
		if _, err := fmt.Sscan(line, &number, &left); err != nil {
			return fmt.Errorf("the window manager said %q of a window", line)
		}
		at[number] = left
	}
	for known, number := range s.numbers {
		if _, ok := at[number]; !ok {
			delete(s.numbers, known)
		}
		delete(at, number)
	}
	if len(at) == 0 {
		return nil
	}
	stood, goes := map[int]bool{}, map[int]string{}
	for _, left := range at {
		stood[left] = true
	}
	var away, back []string
	for _, number := range slices.Sorted(maps.Keys(at)) {
		left, by := at[number], 1
		for stood[left-by] || goes[left-by] != "" {
			by++
		}
		goes[left-by] = number
		away = append(away, fmt.Sprintf("WindowId %s Move w-%dp w+0p", number, by))
		back = append(back, fmt.Sprintf("WindowId %s Move w+%dp w+0p", number, by))
	}
	if err := s.tell(ctx, away...); err != nil {
		return err
	}
	within, cancel := context.WithTimeout(ctx, tellWait)
	defer cancel()
	// stands waits until t's window stands where wanted says.
	stands := func(wanted func(left int) bool) bool {
		held := false
		_ = s.waitFor(within, func() bool {
			in, left, err := t.stands(within)
			held = err == nil && in == window && wanted(left)
			return held || err != nil || in != window
		})
		return held
	}
	found := ""
	moved := stands(func(left int) bool {
		found = goes[left]
		return found != ""
	})
	// They go back whatever comes of it.
	if err := s.tell(context.Background(), back...); err != nil {
		return err
	}
	if moved && stands(func(left int) bool { return left == at[found] }) {
		s.numbers[window] = found
	}
	return nil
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
		within, cancel := context.WithTimeout(context.Background(), tellWait)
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

func (s *screen) dial() (net.Conn, error) { return net.Dial("unix", s.socket()) }

// close ends the window manager and the server, which removes its display's
// own files on a TERM, and removes the screen's folder.
func (s *screen) close() {
	if s.manager != nil {
		s.manager.kill()
	}
	if s.server != nil {
		s.server.end()
	}
	_ = os.RemoveAll(s.dir)
}
