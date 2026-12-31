// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package directchild is how the test build's direct launchers, the
// runtime's and the builds', start a child and end it: a plain child of this
// process leading a process group of its own, killed with this process, which
// the launcher ends and hears end as the keeper ends and hears a spawn.
//
// A process group's number is its leader's pid, which the kernel may give
// another process once the leader is reaped. So the group is signalled only
// while its leader is unreaped: the child's waiter learns of the leader's
// exit without reaping it (waitid with WNOWAIT, as proc.Own waits), kills
// what is left of the group, and only then reaps the leader, under the lock
// every signal takes. A signal asked once the leader was reaped is sent to
// nobody. A grace's kill, armed by Term, is stopped at the reap and by Kill,
// and one whose timer fired as it was stopped finds itself stopped under the
// same lock and sends nothing.
//
// Kill also signals the leader by its own pid, which is its own while it is
// unreaped, so a leader that moved itself out of its group is still ended.
// Signal sends one signal to the leader alone, and Live reads its pid, each
// only until the waiter has heard the leader's exit.
//
// Once the leader has exited, each stream of the child's that the launcher
// reads (Stream) is read for at most PipeBound of waiting in all: bytes
// already written are read whatever the owner's pace, and a stream a
// process outside the group holds open is given up, so the child's end is
// told. A process outside the group that never stops writing is not bounded
// here; the keeper retires whatever runs under a spawn's uid, and the test
// build isolates nothing.
//
// No shipped binary imports this package: only the files of the directlaunch
// build tag do.
package directchild

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/proc"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// PipeBound is how long, in all, a child's stream is waited on once its
// leader has exited.
const PipeBound = time.Second

// ErrGivenUp is a stream given up past PipeBound.
var ErrGivenUp = errors.New("directchild: the stream was held open past its child's end")

// kill sends a signal; a test sees each one here.
var kill = unix.Kill

// A Child is one started child.
type Child struct {
	cmd  *exec.Cmd
	pid  int
	done chan struct{}

	mu      sync.Mutex
	exited  bool      // the leader has exited
	exitAt  time.Time // when the waiter heard it
	reaped  bool      // the leader was reaped: its pid and group's number may be another's
	grace   *time.Timer
	graceOf int // the grace armed now; a callback of another finds itself stopped
	streams []*stream
	state   *os.ProcessState
}

// Start starts cmd as a child that leads a process group of its own and is
// killed when this process ends, and starts its waiter. Its standard
// streams must be files or none, so its reap copies nothing and waits on no
// pipe.
func Start(cmd *exec.Cmd) (*Child, error) {
	for _, s := range []any{cmd.Stdin, cmd.Stdout, cmd.Stderr} {
		switch s.(type) {
		case nil, *os.File:
		default:
			return nil, errors.New("directchild: a child's standard streams are files or none")
		}
	}
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.Setpgid = true
	cmd.SysProcAttr.Pgid = 0
	cmd.SysProcAttr.Pdeathsig = syscall.SIGKILL
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	c := &Child{cmd: cmd, pid: cmd.Process.Pid, done: make(chan struct{})}
	go c.wait()
	return c, nil
}

// Pid is the leader's pid, and its group's number.
func (c *Child) Pid() int { return c.pid }

// Done closes once the leader has exited, what was left of its group was
// killed, and the leader was reaped.
func (c *Child) Done() <-chan struct{} { return c.done }

// wait learns of the leader's exit without reaping it, kills the rest of its
// group while the group's number is still the leader's, stops a grace, and
// reaps the leader, all under the lock every signal takes.
func (c *Child) wait() {
	var info unix.Siginfo
	err := unix.Waitid(unix.P_PID, c.pid, &info, unix.WEXITED|unix.WNOWAIT, nil)
	for err == unix.EINTR {
		err = unix.Waitid(unix.P_PID, c.pid, &info, unix.WEXITED|unix.WNOWAIT, nil)
	}
	c.mu.Lock()
	c.exited, c.exitAt = true, time.Now()
	c.stopGraceLocked()
	if err == nil {
		c.signalLocked(syscall.SIGKILL)
	} else {
		// Another wait took the leader: its pid may be another's already.
		c.reaped = true
	}
	for _, s := range c.streams {
		_ = s.r.SetReadDeadline(c.exitAt.Add(PipeBound))
	}
	_ = c.cmd.Wait()
	c.state = c.cmd.ProcessState
	c.reaped = true
	c.mu.Unlock()
	close(c.done)
}

// signalLocked sends sig to the child's group while its leader is unreaped.
// A pid below 2 names no group of the child's: kill(0) is this process's
// own group and kill(-1) every process this user may signal, so neither is
// ever sent.
func (c *Child) signalLocked(sig syscall.Signal) {
	if c.reaped || c.pid < 2 {
		return
	}
	_ = kill(-c.pid, sig)
}

func (c *Child) stopGraceLocked() {
	if c.grace != nil {
		c.grace.Stop()
		c.grace = nil
	}
	c.graceOf++
}

// Kill ends the child now: its leader through its pid and the rest of its
// group, while the leader is unreaped, and a grace armed by Term is
// stopped.
func (c *Child) Kill() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.stopGraceLocked()
	c.killLocked()
}

func (c *Child) killLocked() {
	if c.reaped || c.pid < 2 {
		return
	}
	_ = kill(c.pid, syscall.SIGKILL)
	c.signalLocked(syscall.SIGKILL)
}

// Signal sends sig to the leader by its own pid while the leader has not
// exited, under the lock its waiter takes before the reap, and answers
// whether it was sent: once the waiter has heard the exit, the pid is about
// to be given back to the kernel, and nothing is sent to it.
func (c *Child) Signal(sig syscall.Signal) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.exited || c.reaped || c.pid < 2 {
		return false
	}
	return kill(c.pid, sig) == nil
}

// Live is the leader's pid while it has not exited, and 0 from the moment
// its waiter hears the exit, which is before the reap, under the same lock.
func (c *Child) Live() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.exited || c.reaped {
		return 0
	}
	return c.pid
}

// Term asks the child's group to end, and kills it once grace has passed
// unless the leader was reaped or the grace stopped first. A Term asked
// once the leader was reaped does nothing.
func (c *Child) Term(grace time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.reaped {
		return
	}
	c.signalLocked(syscall.SIGTERM)
	c.stopGraceLocked()
	of := c.graceOf
	c.grace = time.AfterFunc(grace, func() {
		c.mu.Lock()
		defer c.mu.Unlock()
		if c.graceOf != of {
			return
		}
		c.grace = nil
		c.killLocked()
	})
}

// Exit is the keeper's `exited` of the child as spawn id, once Done has
// closed: its code, or the signal that ended it as the keeper names one, or
// SIGKILL where another wait took its end, as the keeper names an end it
// could not reap.
func (c *Child) Exit(id string) protocol.Exited {
	if c.state == nil {
		name := proc.SignalName(syscall.SIGKILL)
		return protocol.NewExited(id, nil, &name, nil)
	}
	if ws, ok := c.state.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		name := proc.SignalName(ws.Signal())
		return protocol.NewExited(id, nil, &name, nil)
	}
	code := c.state.ExitCode()
	return protocol.NewExited(id, &code, nil, nil)
}

// A Readable is one of a child's streams this process reads: the read end
// of its pipe, or this process's end of its socket.
type Readable interface {
	io.Reader
	SetReadDeadline(time.Time) error
}

// Stream is r read under the child's end: once the leader has exited, its
// reads wait PipeBound in all, and then answer ErrGivenUp.
func (c *Child) Stream(r Readable) io.Reader {
	s := &stream{c: c, r: r, left: PipeBound}
	c.mu.Lock()
	c.streams = append(c.streams, s)
	if c.exited {
		_ = r.SetReadDeadline(c.exitAt.Add(PipeBound))
	}
	c.mu.Unlock()
	return s
}

type stream struct {
	c    *Child
	r    Readable
	left time.Duration // owned by the stream's one reader
}

func (s *stream) Read(p []byte) (int, error) {
	s.c.mu.Lock()
	if s.c.exited {
		if s.left <= 0 {
			s.c.mu.Unlock()
			return 0, ErrGivenUp
		}
		_ = s.r.SetReadDeadline(time.Now().Add(s.left))
	}
	s.c.mu.Unlock()
	start := time.Now()
	n, err := s.r.Read(p)
	// What this read waited since the leader's exit is spent: a read begun
	// before it is charged from the exit. The waiter set a deadline on a
	// read begun before the exit as it heard it.
	s.c.mu.Lock()
	if s.c.exited {
		from := start
		if s.c.exitAt.After(from) {
			from = s.c.exitAt
		}
		s.left -= time.Since(from)
	}
	s.c.mu.Unlock()
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return n, ErrGivenUp
	}
	return n, err
}
