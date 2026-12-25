// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"math"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strconv"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

const (
	// healthPath is where a home that is open answers whoever asks.
	healthPath = "/api/health/ready"
	// askAgainAfter is how long after a home did not answer it is asked again.
	askAgainAfter = 20 * time.Millisecond
	// lastSaidWithin is how long after a home's end what it said is read. It
	// is in the pipe by then, whose end comes with the home's own, unless
	// something that left the home's group holds the pipe too.
	lastSaidWithin = time.Second
)

// Host is this machine: it makes the homes' folders and starts their
// processes.
type Host struct {
	// Cyfrd is the path of the program that is a home.
	Cyfrd string
	// Directory is the account directory's address, which every home is told.
	Directory string
	// Prism and Seed are the folders of the built screen and of the release's
	// seed, or empty.
	Prism, Seed string
	// OneUser has every folder and process be this process's own user's, for
	// a test that does not run as root. Nothing keeps homes apart then.
	OneUser bool
	// Output is where the homes' processes write what is no answer and no
	// status, or nil for nowhere. It is for a test to see: a home that could
	// write to what cyfr-hostd writes to could write in its name.
	Output *os.File
}

// Known is whether the machine has a user or a group of that number.
func Known(id int) bool {
	_, noUser := user.LookupId(strconv.Itoa(id))
	_, noGroup := user.LookupGroupId(strconv.Itoa(id))
	return !errors.As(noUser, new(user.UnknownUserIdError)) || !errors.As(noGroup, new(user.UnknownGroupIdError))
}

func (h *Host) owners(row store.Home) owners {
	uid, gid := os.Geteuid(), os.Getegid()
	if h.OneUser {
		return owners{uid, gid, uid, uid, gid}
	}
	return owners{uid, gid, row.UIDCyfrd, row.UIDTeller, row.UIDCyfrd}
}

// Make makes the home's folders.
func (h *Host) Make(row store.Home) error {
	homes := filepath.Dir(row.Folder)
	if err := os.Mkdir(homes, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	// The homes' users pass through it.
	if err := os.Chmod(homes, 0o711); err != nil {
		return err
	}
	return place(row.Folder).make(h.owners(row))
}

// Unmake takes the home's folders away, with what is in them.
func (h *Host) Unmake(row store.Home) error { return os.RemoveAll(row.Folder) }

// Start starts the home's cyfrd: as the home's user, with an empty
// environment, and with nothing open but its description, its listener, its
// status pipe.
func (h *Host) Start(row store.Home) (Process, error) {
	at, by := place(row.Folder), h.owners(row)
	if err := at.check(by); err != nil {
		return nil, err
	}
	told := control.Hosted(row.ID, row.Host, at.home(), at.tellerSocket(), h.Directory)
	told.Prism, told.Seed = h.Prism, h.Seed
	text, err := told.Encode()
	if err != nil {
		return nil, err
	}

	// The home's end of each is closed here once it has its own.
	description, tell, err := pipe(false, by)
	if err != nil {
		return nil, err
	}
	defer description.Close()
	said, status, err := pipe(true, by)
	if err != nil {
		return nil, errors.Join(err, tell.Close())
	}
	defer said.Close()
	listener, err := listen(at.httpSocket())
	if err != nil {
		return nil, errors.Join(err, tell.Close(), status.Close())
	}
	// This process keeps no listener: a home that is gone is found to be so
	// by whoever connects, who would wait for ever for one nobody serves.
	defer listener.Close()

	cmd := exec.Command(h.Cyfrd, control.Command()...)
	cmd.Dir = "/"
	cmd.Env = []string{}
	if h.Output != nil {
		cmd.Stdout, cmd.Stderr = h.Output, h.Output
	}
	cmd.ExtraFiles = make([]*os.File, 3)
	for fd, file := range map[int]*os.File{control.DescriptionFD: description, control.ListenerFD: listener, control.StatusFD: said} {
		cmd.ExtraFiles[fd-3] = file
	}
	// A session of its own, and with it a group: it has no terminal, whose
	// interrupt is cyfr-hostd's alone, which then closes the homes, and what a
	// home leaves behind is found by its group.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if !h.OneUser {
		cmd.SysProcAttr.Credential = &syscall.Credential{Uid: uint32(by.cyfrd), Gid: uint32(by.group)}
	}
	if err := start(cmd); err != nil {
		return nil, errors.Join(err, tell.Close(), status.Close(), os.Remove(at.httpSocket()))
	}
	p := &process{
		cmd: cmd, host: row.Host, socket: at.httpSocket(), tell: tell, status: status,
		lines: make(chan control.Line), ended: make(chan struct{}),
	}
	// It is written while the home reads, since a pipe may hold less than all
	// of it. A home that ends before it has read it is heard to end.
	go func() {
		_, _ = tell.Write(text)
		_ = tell.Close()
	}()
	go p.hear()
	go p.reap()
	return p, nil
}

// pipe is a pipe between a home and this process: the end that is handed to
// the home, which is the one written to if it writes, and this process's.
// The home's user has it, who may open it anew.
func pipe(homeWrites bool, by owners) (theirs, ours *os.File, err error) {
	var fds [2]int
	if err := unix.Pipe2(fds[:], unix.O_CLOEXEC); err != nil {
		return nil, nil, fmt.Errorf("a pipe: %w", err)
	}
	if !homeWrites {
		fds[0], fds[1] = fds[1], fds[0]
	}
	// This process's end has deadlines, which one that blocks has not.
	err = errors.Join(unix.SetNonblock(fds[0], true), unix.Fchown(fds[1], by.cyfrd, by.group))
	ours, theirs = os.NewFile(uintptr(fds[0]), "a home's pipe"), os.NewFile(uintptr(fds[1]), "a home's pipe")
	if err != nil {
		return nil, nil, errors.Join(err, ours.Close(), theirs.Close())
	}
	return theirs, ours, nil
}

// listen makes the socket the home's requests come by, in the place of one
// that a killed home left, and listens at it.
func listen(path string) (*os.File, error) {
	if err := os.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return nil, err
	}
	fd, err := unix.Socket(unix.AF_UNIX, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("a socket: %w", err)
	}
	socket := os.NewFile(uintptr(fd), path)
	// Bound, it has the mode it has now: the home's teller, which may enter
	// the folder, may at no moment connect.
	err = unix.Fchmod(fd, 0o600)
	if err == nil {
		err = unix.Bind(fd, &unix.SockaddrUnix{Name: path})
	}
	if err == nil {
		err = unix.Listen(fd, control.MaxConnections)
	}
	if err != nil {
		return nil, errors.Join(fmt.Errorf("%s: %w", path, err), socket.Close())
	}
	return socket, nil
}

// Go opens the file of this machine's time zone the first time it writes a
// local time, and leaves it open for whatever is started in that moment. Here
// that is before any home can be. It opens nothing else so.
func init() { _, _ = time.Now().Zone() }

// starting has one home be started at a time.
var starting sync.Mutex

// start starts cmd with no way to a privilege it is not given, and with
// nothing open that it is not handed.
func start(cmd *exec.Cmd) error {
	starting.Lock()
	defer starting.Unlock()
	started := make(chan error, 1)
	go func() {
		// A process has what the thread has that starts it. This one is given
		// up for that, and ends with the goroutine, which never unlocks it.
		runtime.LockOSThread()
		if err := unix.Prctl(unix.PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0); err != nil {
			started <- fmt.Errorf("refusing new privileges: %w", err)
			return
		}
		// What this process was itself started with may have been left open for
		// whatever it starts. Last, so that little can be opened after it.
		if err := unix.CloseRange(3, math.MaxUint32, unix.CLOSE_RANGE_CLOEXEC); err != nil {
			started <- fmt.Errorf("closing what a home is not handed: %w", err)
			return
		}
		started <- cmd.Start()
	}()
	return <-started
}

// process is the cyfrd of one home.
type process struct {
	cmd          *exec.Cmd
	host, socket string
	// tell is the description's pipe and status the home's, each this
	// process's end.
	tell, status *os.File

	lines   chan control.Line
	unheard error
	ended   chan struct{}
	exit    control.Exit
}

func (p *process) Lines() <-chan control.Line { return p.lines }
func (p *process) Unheard() error             { return p.unheard }
func (p *process) Ended() <-chan struct{}     { return p.ended }
func (p *process) Exit() control.Exit         { return p.exit }

// Neither does anything to one that has ended: it is reaped by then, and
// os.Process knows.
func (p *process) Terminate() { _ = p.cmd.Process.Signal(unix.SIGTERM) }
func (p *process) Kill()      { _ = p.cmd.Process.Kill() }

// hear reads the status pipe until it ends, or until what is said is no
// line. A home whose pipe is closed here has no supervisor any more, and
// ends by itself.
func (p *process) hear() {
	defer close(p.lines)
	defer p.status.Close()
	p.unheard = control.Hear(p.status, func(line control.Line) { p.lines <- line })
	if errors.Is(p.unheard, os.ErrDeadlineExceeded) {
		p.unheard = errors.New("what it left behind holds its status pipe")
	}
}

// reap waits for the process to end, and for nothing of it to be left.
func (p *process) reap() {
	// It is seen to have ended and left as it is for now: until it is reaped
	// its number, which is its group's, is nobody else's.
	pid := p.cmd.Process.Pid
	for errors.Is(unix.Waitid(unix.P_PID, pid, nil, unix.WEXITED|unix.WNOWAIT, nil), unix.EINTR) {
	}
	_ = unix.Kill(-pid, unix.SIGKILL)
	_ = p.cmd.Wait()
	ended := p.cmd.ProcessState.Sys().(syscall.WaitStatus)
	if p.exit.Code = ended.ExitStatus(); ended.Signaled() {
		p.exit.Signal = ended.Signal()
	}
	// Neither pipe is waited for any longer, whoever else holds it.
	_ = p.tell.SetWriteDeadline(time.Now())
	_ = p.status.SetReadDeadline(time.Now().Add(lastSaidWithin))
	_ = os.Remove(p.socket)
	close(p.ended)
}

func (p *process) Dial(ctx context.Context) (net.Conn, error) {
	return new(net.Dialer).DialContext(ctx, "unix", p.socket)
}

// answers is whether a home that answers so is open. 200 is what one says
// that is. 404 is what cyfrd says as long as it does not serve the path, and
// goes from here once it does. Any other answer is of a home that is not
// open, or that was not asked as it is to be.
func answers(status int) bool {
	return status == http.StatusOK || status == http.StatusNotFound
}

// Answers asks the home until it answers as one that is open.
func (p *process) Answers(ctx context.Context) error {
	asks := http.Client{
		Transport: &http.Transport{
			DialContext:       func(ctx context.Context, _, _ string) (net.Conn, error) { return p.Dial(ctx) },
			DisableKeepAlives: true,
		},
		// What it answers itself is asked, and not where it sends whom.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	for {
		request, err := http.NewRequestWithContext(ctx, http.MethodGet, "http://"+p.host+healthPath, nil)
		if err != nil {
			return err
		}
		if answer, err := asks.Do(request); err == nil {
			_ = answer.Body.Close()
			if answers(answer.StatusCode) {
				return nil
			}
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(askAgainAfter):
		}
	}
}
