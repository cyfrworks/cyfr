// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"bytes"
	"fmt"
	"maps"
	"os"
	"slices"
	"strconv"
	"time"
)

// lookEvery is how often a driver looks at the processes of its space, in
// the times it does (rest). A var, so a test can shorten it.
var lookEvery = time.Second

// rest is a driver's watch of a program that waits for another work, open and
// doing nothing. What it does of itself shows in what it writes (Stirs) and in
// what it runs: a process seen in two looks in a row that is not one of `own`,
// those the program had before it began anything for its first work.
//
// The looks go on from that work until the program's first native event, since
// a server of the person's own may still be starting then, and again while the
// program waits; never while a turn runs.
type rest struct {
	own     map[process]bool
	begun   bool
	waiting bool
	other   map[process]bool
	look    <-chan time.Time
}

// process is one process of the space: its id, and when it started, so an id
// used again is another's.
type process struct{ id, started string }

// works begins a work, which ends the wait for it.
func (c *Conn) works() error {
	if c.rest.waiting {
		if err := c.looked(); err != nil {
			return err
		}
		c.rest.waiting, c.rest.other, c.rest.look = false, nil, nil
		return nil
	}
	if c.rest.own == nil {
		return c.looked()
	}
	return nil
}

// rests begins the wait.
func (c *Conn) rests() error {
	if c.rest.own == nil || c.rest.waiting {
		return Fail(2, WhyBroken, "a rest of a program that was given no work")
	}
	c.rest.waiting = true
	return c.looked()
}

// looked is one look.
func (c *Conn) looked() error {
	r := &c.rest
	now, err := processes()
	if err != nil {
		return Fail(1, WhyRestless, "the space's processes do not list: "+err.Error())
	}
	if !r.waiting {
		r.own, r.look = now, nil
		if !r.begun {
			r.look = time.After(lookEvery)
		}
		return nil
	}
	maps.DeleteFunc(now, func(p process, _ bool) bool { return r.own[p] })
	for p := range now {
		if r.other[p] {
			return c.Stirs("runs process " + p.id)
		}
	}
	r.other, r.look = now, time.After(lookEvery)
	return nil
}

// Stirs says that the program did `what`: it ends a driver whose program
// waits, and is nothing to one whose program is given a work.
func (c *Conn) Stirs(what string) error {
	if !c.rest.waiting {
		return nil
	}
	return Fail(1, WhyRestless, "the program waits for its next work and "+what)
}

// native says that `e` is to be written: a native event ends a driver whose
// program waits, unwritten, and the first of all ends the looks at what the
// program runs of its own.
func (c *Conn) native(e *Event) error {
	t, _ := e.members[0].value.(string)
	if !slices.Contains(nativeEvents, t) {
		return nil
	}
	if !c.rest.waiting && !c.rest.begun {
		c.rest.begun, c.rest.look = true, nil
	}
	return c.Stirs("wrote " + t)
}

// Marked, when it is not "", keeps the looks to processes started with this
// `NAME=value` in their environment: a test's, whose processes share a machine
// with others. A driver's own space holds its session's alone.
var Marked = ""

// processes are those of the space that run.
func processes() (map[process]bool, error) {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil, err
	}
	all := map[process]bool{}
	for _, e := range entries {
		if _, err := strconv.Atoi(e.Name()); err != nil {
			continue
		}
		stat, err := os.ReadFile(fmt.Sprintf("/proc/%s/stat", e.Name()))
		if err != nil {
			continue
		}
		// The fields after the name, which is in brackets and may hold any:
		// the state is the first and the start the twentieth.
		fields := bytes.Fields(stat[bytes.LastIndexByte(stat, ')')+1:])
		if len(fields) < 20 || fields[0][0] == 'Z' || fields[0][0] == 'X' {
			continue
		}
		if Marked != "" {
			environ, _ := os.ReadFile(fmt.Sprintf("/proc/%s/environ", e.Name()))
			if !slices.ContainsFunc(bytes.Split(environ, []byte{0}), func(v []byte) bool { return string(v) == Marked }) {
				continue
			}
		}
		all[process{e.Name(), string(fields[19])}] = true
	}
	return all, nil
}
