// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"fmt"
	"os/exec"
	"sync"
	"syscall"
	"time"
)

// CheckMessage is the one short message a check sends its program.
const CheckMessage = "Reply with the single word OK."

// CheckWait bounds a check's one message (the vector's check_wait_ms).
const CheckWait = 50 * time.Second

// startCheck answers `check` (the wire's comment): the program sent one
// short message by its own words, answered `ready` once it answered and
// ended well, or `refused`, the driver's kind with the program's last
// words, its output's and standard error's.
func (c *Conn) startCheck(id string) error {
	p := c.program
	if p == nil || len(p.Check) == 0 {
		return c.Refuse(id, "This row's command runs no program CYFR checks.")
	}
	path, stands := find(c.run[0], c.home)
	switch stands {
	case Missing:
		return c.refuseStanding(id, p.Title+" is not installed in this row's folder yet; install it first.", Missing, "")
	case Blocked:
		return c.refuseStanding(id, p.Title+" is in its folder and cannot be run.", Blocked, "")
	}
	argv := append(append([]string{}, c.run...), p.Check...)
	var answer *Event
	c.runAside(func(cancel <-chan struct{}) {
		cmd := exec.Command(path, argv[1:]...)
		cmd.Args = argv
		cmd.Dir = c.home
		out, st, err := runTailed(cmd, c.checkWait(), cancel)
		refuse := func(kind string) { answer = NewEvent("refused").Set("id", id).Set("reason", Reason(kind, out)) }
		switch {
		case err != nil:
			refuse(p.Title + " did not start for CYFR's check")
		case st == 0:
			answer = NewEvent("ready").Set("id", id)
		case st < 0:
			refuse(fmt.Sprintf("%s did not answer CYFR's check within %s", p.Title, span(c.checkWait())))
		default:
			refuse(p.Title + " did not answer CYFR's check")
		}
	}, func(stopped bool) error {
		if stopped {
			return nil
		}
		return c.Emit(answer)
	})
	return nil
}

func (c *Conn) checkWait() time.Duration { return orDefault(c.CheckWait, CheckWait) }

// runTailed runs cmd in a process group of its own, its output and its
// standard error kept together (their last outputKept bytes), until it
// ends, `bound` passes or `cancel` closes, either of which kills the group.
// It answers the output, the status (-1 for a group killed) and an error
// for a command that did not start.
func runTailed(cmd *exec.Cmd, bound time.Duration, cancel <-chan struct{}) ([]byte, int, error) {
	out := &tail{}
	cmd.Stdout, cmd.Stderr = out, out
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true, Pdeathsig: syscall.SIGKILL}
	// A process of the group that holds the output open after the group is
	// killed (one that left it) holds Wait no longer than this.
	cmd.WaitDelay = closeWait
	if err := cmd.Start(); err != nil {
		return nil, 0, err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	timer := time.NewTimer(bound)
	defer timer.Stop()
	select {
	case err := <-done:
		st := status(err)
		if st == killed {
			st = 1
		}
		return out.bytes(), st, nil
	case <-timer.C:
	case <-cancel:
	}
	_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
	<-done
	return out.bytes(), -1, nil
}

// tail keeps the last outputKept bytes written to it.
type tail struct {
	mu sync.Mutex
	b  []byte
}

func (t *tail) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.b = append(t.b, p...)
	if len(t.b) > outputKept {
		t.b = append([]byte{}, t.b[len(t.b)-outputKept:]...)
	}
	return len(p), nil
}

func (t *tail) bytes() []byte {
	t.mu.Lock()
	defer t.mu.Unlock()
	return append([]byte{}, t.b...)
}

// span says a bound as a person reads it.
func span(d time.Duration) string {
	switch {
	case d == time.Minute:
		return "a minute"
	case d >= time.Minute && d%time.Minute == 0:
		return fmt.Sprintf("%d minutes", d/time.Minute)
	}
	return d.String()
}

func orDefault(d, otherwise time.Duration) time.Duration {
	if d > 0 {
		return d
	}
	return otherwise
}
