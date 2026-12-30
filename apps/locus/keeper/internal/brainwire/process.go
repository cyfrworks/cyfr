// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"syscall"
	"time"

	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

const (
	// MaxHarnessLineBytes bounds one line of a harness's output: a tool's
	// result in a line, the largest either harness writes, and room beyond.
	MaxHarnessLineBytes = 64 << 20
	// closeBudget leaves time for reaping the harness and returning from
	// the driver before the keeper's grace expires.
	closeBudget = time.Duration(lb.StopGraceMs)*time.Millisecond - 200*time.Millisecond
	closeWait   = 5 * time.Second
	termAfter   = 2 * time.Second
	termLead    = 150 * time.Millisecond
)

// Process is one running harness process. Each line of its output arrives
// on Lines, nil for one past MaxHarnessLineBytes, after which nothing more
// is read; Done is closed once the process has ended, its status in
// Status.
type Process struct {
	cmd            *exec.Cmd
	stdin          io.WriteCloser
	stdout         io.ReadCloser
	Lines          chan []byte
	Done           chan struct{}
	Status         int
	owner          *Conn
	hasCloseNotice bool
	// Expected is set once the driver knows the process ends by itself (a
	// harness that holds no transcript of the session named): its end ends
	// nothing more.
	Expected bool
}

// ErrNotStarted is all the wire is told of a harness that did not start.
// Why it did not, the command's path and the system's words, may name the
// folder, so it is the driver's standard error's alone.
var ErrNotStarted = errors.New("it did not start")

// Spawn starts `argv`, its standard error the driver's, which the box keeps
// for the person and never hands a thread, in its own process group, so a
// server it starts ends with it, and it ends with the driver. A start that
// fails is said on the driver's standard error and answers ErrNotStarted.
func (c *Conn) Spawn(argv []string) (*Process, error) {
	return c.spawn(argv)
}

// SpawnWithCloseNotice passes the close deadline to a harness that manages
// its own graceful stop. Descriptor 3 receives one Unix millisecond value
// when the driver begins closing, even if the harness already saw EOF.
func (c *Conn) SpawnWithCloseNotice(argv []string) (*Process, error) {
	read, write, err := os.Pipe()
	if err != nil {
		fmt.Fprintf(c.ErrOut, "%s: the shutdown pipe did not open: %v\n", c.name, err)
		return nil, ErrNotStarted
	}
	defer read.Close()
	p, err := c.spawn(argv, read)
	if err != nil {
		_ = write.Close()
		return nil, err
	}
	go func() {
		defer write.Close()
		select {
		case <-c.closing:
			_, _ = fmt.Fprintln(write, c.CloseDeadline().UnixMilli())
		case <-p.Done:
		}
	}()
	return p, nil
}

func (c *Conn) spawn(argv []string, files ...*os.File) (*Process, error) {
	p, err := spawn(argv, c.Env, c.ErrOut, files...)
	if err != nil {
		fmt.Fprintf(c.ErrOut, "%s: the harness did not start: %v\n", c.name, err)
		return nil, ErrNotStarted
	}
	p.owner = c
	p.hasCloseNotice = len(files) > 0
	return p, nil
}

func spawn(argv, env []string, errOut io.Writer, files ...*os.File) (*Process, error) {
	path, err := exec.LookPath(argv[0])
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(path, argv[1:]...)
	cmd.Args, cmd.Env = argv, environ(env)
	cmd.Stderr = errOut
	cmd.ExtraFiles = files
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true, Pdeathsig: syscall.SIGKILL}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	p := &Process{cmd: cmd, stdin: stdin, stdout: stdout, Lines: make(chan []byte), Done: make(chan struct{})}
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		reader := NewLineReader(stdout, MaxHarnessLineBytes)
		for {
			line, err := reader.Next()
			if line != nil || errors.Is(err, ErrLineTooLong) {
				p.Lines <- line
			}
			if err != nil {
				return
			}
		}
	}()
	go func() {
		<-stopped
		if err := cmd.Wait(); err != nil {
			p.Status = 1
			var exit *exec.ExitError
			if errors.As(err, &exit) && exit.ExitCode() > 0 {
				p.Status = exit.ExitCode()
			}
		}
		close(p.Done)
	}()
	return p, nil
}

// Write writes one line to the harness: a harness that does not take it
// has ended, which ends the driver.
func (p *Process) Write(line []byte) error {
	if _, err := p.stdin.Write(append(line, '\n')); err != nil {
		return Fail(1, WhyEnded, "the harness's input: "+err.Error())
	}
	return nil
}

// WriteUnchecked writes one line and ignores a failure: the process's
// end, which it may have reached already, says what happened.
func (p *Process) WriteUnchecked(line []byte) {
	_, _ = p.stdin.Write(append(line, '\n'))
}

// Bound closes `overdue` once `due` has passed or `stop` is closed, and then
// stops the harness: one that does not read would hold a write to it for
// ever. `inTime`, called once, ends the bound and says whether it was before
// that: the harness is stopped only where it says no.
func (p *Process) Bound(due time.Time, stop <-chan struct{}) (overdue <-chan struct{}, inTime func() bool) {
	late, done, over := make(chan struct{}), make(chan struct{}), time.After(time.Until(due))
	var closingDue <-chan struct{}
	if p.owner != nil {
		closingDue = p.owner.CloseDue()
	}
	go func() {
		select {
		case done <- struct{}{}:
			return
		case <-over:
		case <-stop:
		case <-closingDue:
		}
		close(late)
		p.Stop()
	}()
	return late, func() bool {
		select {
		case <-done:
			return true
		case <-late:
			return false
		}
	}
}

// WriteBy writes one line to the harness as Write does, stopping one that has
// not taken it by `due`; `inTime` says whether it did.
func (p *Process) WriteBy(due time.Time, line []byte) (inTime bool, err error) {
	_, within := p.Bound(due, nil)
	err = p.Write(line)
	return within(), err
}

// Stop closes the harness's input and waits for its end, then ends its
// process group, so a server it started ends with it. A harness still
// running after termAfter receives TERM, and one still running at closeWait
// is killed. The driver's deadline can shorten both waits while Stop runs.
func (p *Process) Stop() {
	pgid := p.cmd.Process.Pid
	termAt := time.Now().Add(termAfter)
	term := time.NewTimer(time.Until(termAt))
	defer term.Stop()
	terminate := term.C
	kill := time.NewTimer(closeWait)
	defer kill.Stop()
	var closing, closeDue <-chan struct{}
	if p.owner != nil {
		closing, closeDue = p.owner.closing, p.owner.CloseDue()
	}
	_ = p.stdin.Close()
	for {
		select {
		case <-p.Lines:
		case <-p.Done:
			_ = syscall.Kill(-pgid, syscall.SIGKILL)
			return
		case <-closing:
			closing = nil
			if before := p.owner.CloseDeadline().Add(-termLead); !p.hasCloseNotice && terminate != nil && before.Before(termAt) {
				term.Reset(time.Until(before))
			}
		case <-terminate:
			terminate = nil
			select {
			case <-closeDue:
				continue
			default:
			}
			_ = syscall.Kill(-pgid, syscall.SIGTERM)
		case <-kill.C:
			_ = syscall.Kill(-pgid, syscall.SIGKILL)
			_ = p.stdout.Close()
			terminate = nil
			closeDue = nil
		case <-closeDue:
			_ = syscall.Kill(-pgid, syscall.SIGKILL)
			_ = p.stdout.Close()
			terminate = nil
			closeDue = nil
		}
	}
}
