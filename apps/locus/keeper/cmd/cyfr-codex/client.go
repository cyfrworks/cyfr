// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// client asks one app-server one request at a time, away from the driver's
// loop: a start until its thread is open, and a listing, a removal or a
// status for as long as each takes. Its errors are the driver's own
// sentences, never Codex's or the system's words, since a refusal carries
// them to the wire.
type client struct {
	p *brainwire.Process
	n int
	// stop closes when it is to answer no more.
	stop <-chan struct{}
	// kept are the notifications Codex wrote meanwhile, in order.
	kept [][]byte
}

var (
	errRefusedStart = errors.New("it refused to start")
	errAsked        = errors.New("it asked the person something, which nobody answered")
	errUnreadable   = errors.New("it answered in a way CYFR does not read")
)

// openClient starts an app-server by `spawn` and says hello to it, for at
// most until `stop` closes.
func openClient(spawn func(words ...string) (*brainwire.Process, error), stop <-chan struct{}) (*client, error) {
	p, err := spawn(appServer)
	if err != nil {
		return nil, err
	}
	c := &client{p: p, stop: stop}
	_, refusal, err := c.answer(initializeLine, initializedLine())
	if refusal != nil {
		err = errRefusedStart
	}
	if err != nil {
		c.close()
		return nil, err
	}
	return c, nil
}

// errEnded is an app-server that ended before it answered.
var errEnded = errors.New("it ended before it answered")

// refusal is an error Codex answered a request with.
type refusal struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// ask sends the request `method` and reads its result into `result`. A
// refusal is Codex's own answer; the error is one that did not come.
func (c *client) ask(method string, params any, result any) (*refusal, error) {
	return c.read(func(id string) []byte { return request(id, method, params) }, result)
}

func (c *client) read(build func(id string) []byte, result any) (*refusal, error) {
	raw, refused, err := c.answer(build)
	if err != nil || refused != nil {
		return refused, err
	}
	if json.Unmarshal(raw, result) != nil {
		return nil, errUnreadable
	}
	return nil, nil
}

// answerWait bounds each answer of an app-server's, a start's as any
// other's, from the first byte written to ask for it. Each has a bound of its
// own, so a start of many steps, a long thread read back page by page among
// them, goes on for as long as Codex goes on answering. A var, so a test can
// shorten it.
var answerWait = 150 * time.Second

// answer writes the request `build` makes, reads to its answer and writes
// the lines `then` that follow one, all within answerWait. A write that fails
// is not the end of the asking: the app-server's own end is, or the bound.
func (c *client) answer(build func(id string) []byte, then ...[]byte) (json.RawMessage, *refusal, error) {
	c.n++
	id := fmt.Sprintf("cyfr-once-%d", c.n)
	overdue, inTime := c.bound()
	c.p.WriteUnchecked(build(id))
	m, err := c.answerTo(id, overdue)
	if err == nil {
		for _, line := range then {
			c.p.WriteUnchecked(line)
		}
	}
	if !inTime() {
		return nil, nil, brainwire.ErrUnanswered
	}
	return m.Result, m.Error, err
}

// answerTo reads to the answer of the request `id`, keeping the notifications
// before it. A request of Codex's that asks the person something ends it,
// unanswered.
func (c *client) answerTo(id string, overdue <-chan struct{}) (rpc, error) {
	for {
		m, line, err := c.next(overdue)
		if err != nil {
			return rpc{}, err
		}
		var got string
		_ = json.Unmarshal(m.ID, &got)
		switch {
		case m.Method == "" && got == id:
			return m, nil
		case m.Method != "" && len(m.ID) == 0:
			c.kept = append(c.kept, line)
		}
	}
}

// bound closes `overdue` once answerWait has passed, or the asking is to
// stop, and then stops the app-server: one that does not read would hold a
// write to it for ever. `inTime`, called once, ends the bound and says whether
// it was before that: the app-server is stopped only where it says no.
func (c *client) bound() (overdue <-chan struct{}, inTime func() bool) {
	late, done, over := make(chan struct{}), make(chan struct{}), time.After(answerWait)
	go func() {
		select {
		case done <- struct{}{}:
			return
		case <-over:
		case <-c.stop:
		}
		close(late)
		c.p.Stop()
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

// next is Codex's next line that reads, its requests refused or, when one
// asks the person something, the end of the asking.
func (c *client) next(overdue <-chan struct{}) (rpc, []byte, error) {
	for {
		select {
		case line := <-c.p.Lines:
			if line == nil {
				return rpc{}, nil, errors.New("it wrote a line past its bound")
			}
			var m rpc
			if json.Unmarshal(line, &m) != nil {
				continue
			}
			if m.Method != "" && len(m.ID) > 0 {
				if asksThePerson(m.Method) {
					return rpc{}, nil, errAsked
				}
				c.p.WriteUnchecked(refuseLine(m.ID, m.Method))
				continue
			}
			return m, line, nil
		case <-overdue:
			return rpc{}, nil, brainwire.ErrUnanswered
		case <-c.p.Done:
			return rpc{}, nil, errEnded
		}
	}
}

// close closes the app-server.
func (c *client) close() { c.p.Stop() }

// pages is every entry of a listing of Codex's, `method` asked again with
// each page's cursor to its last. One that names a cursor twice never ends,
// and is no listing.
func (c *client) pages(method string, params map[string]any) ([]json.RawMessage, *refusal, error) {
	var entries []json.RawMessage
	var cursors []string
	for {
		var page struct {
			Data       *[]json.RawMessage `json:"data"`
			NextCursor *string            `json:"nextCursor"`
		}
		if refused, err := c.ask(method, params, &page); refused != nil || err != nil {
			return nil, refused, err
		}
		if page.Data == nil {
			return nil, nil, errUnreadable
		}
		entries = append(entries, *page.Data...)
		if page.NextCursor == nil || *page.NextCursor == "" {
			return entries, nil, nil
		}
		if slices.Contains(cursors, *page.NextCursor) {
			return nil, nil, errUnreadable
		}
		cursors = append(cursors, *page.NextCursor)
		params["cursor"] = *page.NextCursor
	}
}

// sourceKinds are every kind of source a thread is listed under. Codex
// records an app-server's thread as `vscode` (0.167.0 to 0.179.0), and a
// listing naming no kind leaves out some.
var sourceKinds = []string{"cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview", "subAgentCompact",
	"subAgentThreadSpawn", "subAgentOther", "unknown"}

// absent says whether Codex's own complete listing of its folder's
// threads, of every provider and source, archived and not, lacks `thread`.
// A listing it refused or did not finish proves nothing: it says so when a
// part of the folder cannot be read.
func (c *client) absent(thread string) (bool, error) {
	for _, archived := range []bool{false, true} {
		entries, refused, err := c.pages("thread/list", map[string]any{"modelProviders": []string{}, "sourceKinds": sourceKinds, "archived": archived})
		if refused != nil {
			err = errors.New("it did not list its threads")
		}
		if err != nil {
			return false, err
		}
		for _, raw := range entries {
			var entry struct {
				ID string `json:"id"`
			}
			if json.Unmarshal(raw, &entry) != nil || entry.ID == "" {
				return false, errUnreadable
			}
			if entry.ID == thread {
				return false, nil
			}
		}
	}
	return true, nil
}

// apart runs `work` away from the driver's loop, one at a time, and what
// it answers in the loop. Its `stop` closes with the driver's harness
// (Close), which waits for it; the client it leaves is closed then.
func (d *driver) apart(work func(stop <-chan struct{}) (then func() error, left *client)) {
	a := &aside{stop: make(chan struct{}), ended: make(chan struct{})}
	d.aside = a
	go func() {
		defer close(a.ended)
		then, left := work(a.stop)
		select {
		case <-a.stop:
		default:
			select {
			case d.inbox <- func() error { d.aside = nil; return then() }:
				return
			case <-a.stop:
			}
		}
		if left != nil {
			left.close()
		}
	}()
}

type aside struct{ stop, ended chan struct{} }

// once runs `work` with an app-server of its own, closed before what it
// answers is written; `failed` answers one that did not start.
func (d *driver) once(failed func(error) error, work func(c *client) func() error) error {
	d.apart(func(stop <-chan struct{}) (func() error, *client) {
		c, err := openClient(d.spawn, stop)
		if err != nil {
			return func() error { return failed(err) }, nil
		}
		defer c.close()
		return work(c), nil
	})
	return nil
}

func (d *driver) spawn(words ...string) (*brainwire.Process, error) {
	return d.c.Spawn(append(append([]string{}, d.harnessCommand...), words...))
}
