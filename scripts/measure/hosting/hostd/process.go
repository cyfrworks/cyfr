// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"os"
	"os/exec"
	"syscall"
	"time"
)

// Users are a home's own: nothing else on the machine runs as either, and
// the group is theirs alone.
type Users struct{ Cyfrd, Teller, Group uint32 }

// A process of a home's, from its start until it is reaped.
type process struct {
	cmd *exec.Cmd
	// Closed once it has ended and is reaped; code is set before.
	ended chan struct{}
	// Its exit code, -1 when a signal ended it.
	code int
}

// start runs the program as the user, in the home's group and no other, with
// an empty environment, what it writes going to log, and given as its
// descriptors 3 and on.
func start(user, group uint32, log *os.File, given []*os.File, program string, args ...string) (*process, error) {
	cmd := exec.Command(program, args...)
	cmd.Dir = "/"
	cmd.Env = []string{}
	cmd.Stdout, cmd.Stderr = log, log
	cmd.ExtraFiles = given
	// Its own process group, so that a terminal's interrupt reaches hostd
	// alone, which then closes the homes.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if os.Geteuid() == 0 {
		cmd.SysProcAttr.Credential = &syscall.Credential{Uid: user, Gid: group}
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	p := &process{cmd: cmd, ended: make(chan struct{})}
	go func() {
		_ = cmd.Wait()
		p.code = cmd.ProcessState.ExitCode()
		close(p.ended)
	}()
	return p, nil
}

func (p *process) pid() int { return p.cmd.Process.Pid }

// The signals to one that has ended go nowhere: it is reaped by now, and
// os.Process knows.
func (p *process) terminate() { _ = p.cmd.Process.Signal(syscall.SIGTERM) }
func (p *process) kill()      { _ = p.cmd.Process.Kill() }

// end tells it to stop and answers once it has, killed when it takes longer
// than within.
func (p *process) end(within time.Duration) {
	p.terminate()
	select {
	case <-p.ended:
	case <-time.After(within):
		p.kill()
		<-p.ended
	}
}
