// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"errors"
	"fmt"
	"os/exec"
	"slices"
	"time"
)

// CheckMessage is the one short message a check sends its program.
const CheckMessage = "Reply with the single word OK."

const (
	// StatusWait bounds a whole status, the version read and the account
	// (the vector's status_wait_ms).
	StatusWait = 50 * time.Second
	// CheckWait bounds a check's one message (the vector's check_wait_ms).
	CheckWait = 50 * time.Second
)

// Account is what a program's own account answer says: Standing one of the
// wire's `accounts`, Plan the plan it names beside SignedIn, and
// Connections what each credential is for beside KeySet, where it says.
type Account struct {
	Standing    string
	Plan        string
	Connections []string
}

// Probe is what a driver's hook runs its program with for a status or a
// check: the row's command, the version just read, and Stop, closed once
// the bound has passed or the driver ends, by when the hook answers.
type Probe struct {
	c       *Conn
	Version string
	Home    string
	Stop    <-chan struct{}
}

// ErrUnanswered is a program that did not answer a hook by Stop.
var ErrUnanswered = errors.New("it did not answer in time")

// Command is the row's command as run, and Conn the wire it is asked on, for
// a hook that speaks to its program as its driver does.
func (p *Probe) Command() []string { return p.c.run }
func (p *Probe) Conn() *Conn       { return p.c }

// Run runs the row's command followed by `words` to its end or Stop, a
// process group of its own, and answers what it wrote on its output.
func (p *Probe) Run(words ...string) (Ran, error) {
	argv := append(append([]string{}, p.c.run...), words...)
	path, program := find(argv[0], p.c.home)
	if program != "" {
		return Ran{}, ErrNotStarted
	}
	cmd := exec.Command(path, argv[1:]...)
	cmd.Dir = p.c.home
	ran, err := p.c.runBounded(cmd, argv, p.Stop)
	switch {
	case err != nil:
		return Ran{}, ErrNotStarted
	case ran.Status < 0:
		return Ran{}, ErrUnanswered
	}
	return ran, nil
}

// Spawn starts the row's command followed by `words` as a process the hook
// speaks a protocol to and stops itself (Conn.Spawn).
func (p *Probe) Spawn(words ...string) (*Process, error) {
	return p.c.Spawn(append(append([]string{}, p.c.run...), words...))
}

// AtLeast says whether the version read is `floor` or later.
func (p *Probe) AtLeast(floor [3]int) bool { return !below(p.Version, floor) }

// offered are what the driver does with the row's program by a documented
// way.
func (c *Conn) offered() []string {
	return slices.DeleteFunc(slices.Clone(offers), func(offer string) bool {
		switch offer {
		case "update":
			return !c.managed || len(c.program.Update) == 0
		default:
			return c.program.Check == nil
		}
	})
}

// startStatus answers `status` (the wire's comment): how the program
// stands, its version and its account, each by the program's own way, with
// no message sent. It is read afresh each time, and one whose driver ends
// meanwhile is not answered.
func (c *Conn) startStatus(id string) error {
	if c.program == nil {
		return c.Refuse(id, "This row's command runs no program CYFR reads.")
	}
	var answer *Event
	c.runAside(func(cancel <-chan struct{}) { answer = c.status(id, cancel) }, func(stopped bool) error {
		if stopped {
			return nil
		}
		return c.Emit(answer)
	})
	return nil
}

func (c *Conn) status(id string, cancel <-chan struct{}) *Event {
	stop, done := within(orDefault(c.StatusWait, StatusWait), cancel)
	defer done()
	version, program := c.readVersion(stop)
	e := NewEvent("status").Set("id", id).Set("program", program).Set("offers", c.offered()).SetOptional("version", version)
	if program != Available {
		return e
	}
	account := Account{Standing: Unknown}
	if c.program.Account != nil {
		var err error
		if account, err = c.program.Account(&Probe{c, version, c.home, stop}); err != nil {
			// No `account` member says it did not answer.
			fmt.Fprintf(c.ErrOut, "%s: the account: %v\n", c.name, err)
			return e
		}
	}
	e.Set("account", account.Standing)
	if account.Standing == SignedIn && IsPlan(account.Plan) {
		e.Set("plan", account.Plan)
	}
	if named := slices.DeleteFunc(account.Connections, func(s string) bool { return !IsID(s) }); account.Standing == KeySet && len(named) > 0 {
		e.Set("connections", named[:min(len(named), MaxList)])
	}
	return e
}

// startCheck answers `check` (the wire's comment) of a program at its
// floor: the hook's one message, `ready` once it says the program answered,
// or `refused` with the driver's kind and the words the program gave with
// its error.
func (c *Conn) startCheck(id string) error {
	p := c.program
	if p == nil || p.Check == nil {
		title := "This row's program"
		if p != nil {
			title = p.Title
		}
		return c.Refuse(id, title+" has no documented way to be checked, so CYFR does not offer it.")
	}
	var err error
	c.runAside(func(cancel <-chan struct{}) {
		stop, done := within(orDefault(c.CheckWait, CheckWait), cancel)
		defer done()
		err = p.Check(&Probe{c, c.version, c.home, stop})
	}, func(stopped bool) error {
		switch {
		case stopped:
			return nil
		case err == nil:
			return c.Emit(NewEvent("ready").Set("id", id))
		}
		return c.Refuse(id, Reason(p.Title+" did not answer CYFR's check", []byte(err.Error())))
	})
	return nil
}
