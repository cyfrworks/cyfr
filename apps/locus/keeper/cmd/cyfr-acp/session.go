// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"slices"
	"strconv"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// What a command asks of the program beside its running session, a listing of
// its models: in a process of its own, beside the driver's loop (apart), which
// leaves none. What it leaves to be tidied up after its answer goes on beside
// the loop too (tidying), until the driver closes.

// apart runs `work` beside the driver's loop and hands the loop what it
// answers. Close stops it, and returns once it has ended its program.
func (d *driver) apart(work func(stop <-chan struct{}) func() error) error {
	stop, done := make(chan struct{}), make(chan struct{})
	d.stopApart = func() <-chan struct{} {
		close(stop)
		return done
	}
	go func() {
		defer close(done)
		answer := work(stop)
		select {
		case d.inbox <- func() error {
			d.stopApart = nil
			return answer()
		}:
		case <-stop:
		}
	}()
	return nil
}

// left is how a command ended beside the loop: well, when it is zero, or
// refused with the driver's own sentence, `why` it is no plain refusal, or
// signed out.
type left struct {
	words, why string
	signedOut  bool
}

func plainly(words string) left  { return left{words: words} }
func unproven(words string) left { return left{words: words, why: brainwire.Uncertain} }

// answerWith answers the command `id` with `e` when it ended well.
func (d *driver) answerWith(id string, l left, e *brainwire.Event) error {
	switch {
	case l.signedOut:
		return d.c.RefuseSignedOut(id, d.p.signedOutSentence)
	case l.why != "":
		return d.c.RefuseAs(id, l.why, l.words)
	case l.words != "":
		return d.c.Refuse(id, l.words)
	}
	return d.c.Emit(e)
}

// ran runs the row's command followed by `words` to its end, within
// `answerWait` and until `stop`, and answers its status, never 0 for one a
// signal ended.
func (d *driver) ran(stop <-chan struct{}, words ...string) (int, error) {
	select {
	case <-stop:
		return 0, brainwire.ErrUnanswered
	case <-d.c.CloseDue():
		return 0, brainwire.ErrUnanswered
	default:
	}
	p, err := d.c.Spawn(append(append([]string{}, d.harnessCommand...), words...))
	if err != nil {
		return 0, err
	}
	defer p.Stop()
	deadline := time.After(d.answerWait)
	for {
		select {
		case line := <-p.Lines:
			if line == nil {
				return 0, errPastBound
			}
		case <-p.Done:
			return p.Status, nil
		case <-deadline:
			return 0, brainwire.ErrUnanswered
		case <-stop:
			return 0, brainwire.ErrUnanswered
		case <-d.c.CloseDue():
			return 0, brainwire.ErrUnanswered
		}
	}
}

// errAsked is a program that asked the person something in a command that
// is no turn: it was cancelled, and the command is refused.
var errAsked = errors.New("it asked a question, which CYFR answers for no one")

var (
	errEnded     = errors.New("it ended before it answered")
	errPastBound = errors.New("it wrote a line past its bound")
)

// oneOff is a program of a command's own, started for a few requests and
// stopped after. Its errors are the driver's own sentences, never the
// program's or the system's words, since a refusal carries them to the
// wire.
type oneOff struct {
	p *brainwire.Process
	n int
	// wait bounds each request's answer, each its own, and stop, where it is
	// set, closes when it is to answer no more.
	wait     time.Duration
	stop     <-chan struct{}
	closeDue <-chan struct{}
	init     initialized
	caps     agentCapabilities
	// options are the config options of its session, as the program last
	// answered or told of them.
	options []configOption
	closed  bool
}

// open starts the program for a session of the driver's own, one it can
// drive.
func (d *driver) open(stop <-chan struct{}) (*oneOff, error) {
	o, err := d.greet(stop)
	if err != nil {
		return nil, err
	}
	if _, why := qualify(d.p, o.init, o.caps); why != "" {
		o.close()
		return nil, errors.New("it is no version CYFR drives")
	}
	return o, nil
}

// greet starts the program and reads what it answers `initialize` with, at
// CYFR's protocol version.
func (d *driver) greet(stop <-chan struct{}) (*oneOff, error) {
	p, err := d.c.Spawn(append(append([]string{}, d.harnessCommand...), d.p.args...))
	if err != nil {
		return nil, err
	}
	o := &oneOff{p: p, wait: d.answerWait, stop: stop, closeDue: d.c.CloseDue()}
	answer, err := o.call("initialize", initializeParams())
	switch {
	case err != nil:
	case answer.Error != nil || json.Unmarshal(answer.Result, &o.init) != nil:
		err = errors.New("it refused to start")
	case json.Unmarshal(o.init.Capabilities, &o.caps) != nil || string(o.init.ProtocolVersion) != strconv.Itoa(protocolVersion):
		err = errors.New("it is no version CYFR drives")
	}
	if err != nil {
		o.close()
		return nil, err
	}
	return o, nil
}

// close ends the program, once.
func (o *oneOff) close() {
	if !o.closed {
		o.closed = true
		o.p.Stop()
	}
}

// call writes one request and reads to its answer, within a bound of its
// own. A question of the program's is cancelled, and the request that asked
// it is then awaited no longer than cleanupWait.
func (o *oneOff) call(method string, params any) (rpc, error) {
	select {
	case <-o.stop:
		return rpc{}, brainwire.ErrUnanswered
	case <-o.closeDue:
		return rpc{}, brainwire.ErrUnanswered
	default:
	}
	stop := o.stop
	if method == "session/new" {
		// Once a disposable session is being made, its id is needed to
		// remove it. Keep reading through shutdown up to its deadline.
		stop = nil
	}
	due := time.Now().Add(o.wait)
	over := time.NewTimer(time.Until(due))
	defer over.Stop()
	o.n++
	if err := o.writeBy(due, request(o.n, method, params)); err != nil {
		return rpc{}, err
	}
	asked := false
	var afterQuestion <-chan time.Time
	for {
		select {
		case line := <-o.p.Lines:
			if line == nil {
				return rpc{}, errPastBound
			}
			var m rpc
			if json.Unmarshal(line, &m) != nil {
				continue
			}
			switch {
			case m.Method == "" && idKey(m.ID) == strconv.Itoa(o.n):
				if asked {
					return rpc{}, errAsked
				}
				return m, nil
			case asksPerson(m.Method) && len(m.ID) > 0:
				if !asked {
					asked = true
					if short := time.Now().Add(cleanupWait); short.Before(due) {
						due = short
					}
					afterQuestion = time.After(time.Until(due))
				}
				if o.writeBy(due, cancelledLine(m)) != nil {
					return rpc{}, errAsked
				}
			default:
				o.heard(m)
			}
		case <-o.p.Done:
			return rpc{}, errEnded
		case <-afterQuestion:
			return rpc{}, errAsked
		case <-over.C:
			if asked {
				return rpc{}, errAsked
			}
			return rpc{}, brainwire.ErrUnanswered
		case <-stop:
			return rpc{}, brainwire.ErrUnanswered
		case <-o.closeDue:
			return rpc{}, brainwire.ErrUnanswered
		}
	}
}

// writeBy stops a harness that holds a write past the request's bound. A
// harness that has taken the request can still remove a disposable session
// when its caller stops waiting for the answer.
func (o *oneOff) writeBy(due time.Time, line []byte) error {
	inTime, err := o.p.WriteBy(due, line)
	if !inTime {
		return brainwire.ErrUnanswered
	}
	if err != nil {
		return errors.New("it ended before it was asked")
	}
	return nil
}

// heard takes a line of the program's that answers nothing and asks the
// person nothing: a session update is read, a request refused.
func (o *oneOff) heard(m rpc) {
	switch {
	case m.Method != "" && len(m.ID) > 0:
		o.p.WriteUnchecked(refuseLine(m.ID, m.Method))
	case m.Method == "session/update":
		var n struct {
			Update json.RawMessage `json:"update"`
		}
		_ = json.Unmarshal(m.Params, &n)
		if options := changedOptions(n.Update); options != nil {
			o.options = options
		}
	}
}

var errPages = errors.New("its listing of its sessions had no end CYFR could read")

func listParams(cursor string) map[string]any {
	params := map[string]any{}
	if cursor != "" {
		params["cursor"] = cursor
	}
	return params
}

// readPage reads one page of a session/list: whether it has the session,
// and the next page's cursor, "" for the last. A page that is no list, or
// holds an entry that names no session, is no page.
func readPage(result json.RawMessage, session string) (here bool, next string, err error) {
	var page struct {
		Sessions []struct {
			ID string `json:"sessionId"`
		} `json:"sessions"`
		Next string `json:"nextCursor"`
	}
	if json.Unmarshal(result, &page) != nil || page.Sessions == nil {
		return false, "", errPages
	}
	for _, s := range page.Sessions {
		if s.ID == "" {
			return false, "", errPages
		}
		here = here || s.ID == session
	}
	return here, page.Next, nil
}

// cleanupWait bounds each request to remove a disposable session, and
// removalWait bounds removal by the program's own command. During driver
// shutdown those requests share its deadline.
const (
	cleanupWait = 3 * time.Second
	removalWait = 12 * time.Second
)

// discard removes the session a listing made for itself, and says whether the
// program said that it did: by the profile's own removal, once the program that
// made it has ended, or by its delete. It held no word of anybody's, so nobody
// waits for it, and nothing but the program's answer is asked of it.
func (d *driver) discard(o *oneOff, session string) bool {
	if d.p.removal != nil {
		o.close()
		// A command may take a part of an id for another session's.
		if !brainwire.IsUUID(session) {
			return false
		}
		bound, over := context.WithTimeout(context.Background(), removalWait)
		defer over()
		status, err := d.ran(bound.Done(), slices.Concat(d.p.removal, []string{session})...)
		return err == nil && status == 0
	}
	o.stop, o.wait = d.c.CloseDue(), cleanupWait
	m, err := o.call("session/delete", map[string]any{"sessionId": session})
	return err == nil && deletes(m)
}

// deletes says a session/delete's answer is one of a session deleted:
// ACP's success, or that there is none.
func deletes(m rpc) bool { return m.Error == nil || m.Error.Code == codeNotFound }

// removes says the program has a documented way to remove a session, so that
// one of the driver's own can be made.
func (d *driver) removes(caps agentCapabilities) bool {
	if d.p.removal != nil {
		return !d.before(d.p.hasRemoval)
	}
	return offered(caps.Session.Delete)
}

// fresh makes a session of the command's own in `cwd`, with no server.
func (d *driver) fresh(o *oneOff, cwd, what string) (sessionAnswer, left) {
	var made sessionAnswer
	m, err := o.call("session/new", map[string]any{"cwd": cwd, "mcpServers": []any{}})
	switch {
	case err != nil:
		return made, plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err))
	case m.Error != nil && m.Error.Code == codeSignIn:
		return made, left{signedOut: true}
	case m.Error != nil:
		return made, plainly(brainwire.Reason(fmt.Sprintf("%s did not %s", d.p.title, what), []byte(m.Error.Message)))
	case json.Unmarshal(m.Result, &made) != nil || !brainwire.IsID(made.SessionID):
		return made, unproven(fmt.Sprintf("%s did not %s: it opened a session it did not name.", d.p.title, what))
	}
	o.options = made.Options
	return made, left{}
}

// ---------------------------------------------------------------------------
// Models

// models lists the program's models as a session of its own offers them: a
// disposable one of the driver's, even while one runs, whose model the
// listing must not change, or the running one's where the program removes
// no session.
//
// A person waits on it at a page, so it is answered as soon as the program
// named its models, and refused at modelsWait. That session is removed after
// (tidying): however it goes with that, the models are those the program has.
func (d *driver) models(id string) error {
	running, caps, options := d.running() && !d.signedOut, d.caps, d.answer.Options
	var made <-chan listing
	if !running || d.removes(caps) {
		made = d.tidying(d.sessionModels)
	}
	return d.apart(func(stop <-chan struct{}) func() error {
		var models []brainwire.Model
		var ended left
		if made == nil {
			models = listedModels(options, map[string][]string{current(options, "model"): selectedEfforts(options)})
		} else {
			select {
			case l := <-made:
				models, ended = l.models, l.ended
			case <-time.After(d.modelsWait):
				ended = plainly(d.p.title + " did not list its models in time.")
			case <-stop:
			}
		}
		return func() error {
			access := make([]brainwire.Choice, 0, len(d.p.access))
			for _, a := range d.p.access {
				access = append(access, a.Choice)
			}
			return d.answerWith(id, ended, brainwire.NewEvent("models").Set("id", id).Set("models", models).Set("access", access))
		}
	})
}

// listing is the program's models, or how the listing of them ended.
type listing struct {
	models []brainwire.Model
	ended  left
}

// tidying runs `work` beside the loop, past the answer it says, and hands that
// over. Its `stop` closes as the driver does, which then waits for it within
// its own deadline.
func (d *driver) tidying(work func(stop <-chan struct{}, said func(listing))) <-chan listing {
	said := make(chan listing, 1)
	t := tidied{stop: make(chan struct{}), done: make(chan struct{})}
	d.tidies = append(slices.DeleteFunc(d.tidies, tidied.over), t)
	go func() {
		defer close(t.done)
		work(t.stop, func(l listing) { said <- l })
	}()
	return said
}

// tidied is work beside the loop that outlives its answer.
type tidied struct{ stop, done chan struct{} }

func (t tidied) over() bool {
	select {
	case <-t.done:
		return true
	default:
		return false
	}
}

// sessionModels says the models a disposable session offers in the driver's
// folder, whose configuration names them, each with the efforts it offers
// once selected, and removes that session then. A session the program would
// keep is not made.
func (d *driver) sessionModels(stop <-chan struct{}, said func(listing)) {
	const what = "list its models"
	refuse := func(l left) { said(listing{ended: l}) }
	o, err := d.open(stop)
	if err != nil {
		refuse(plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err)))
		return
	}
	defer o.close()
	if !d.removes(o.caps) {
		refuse(left{words: d.p.title + " lists its models in a session alone, and has no documented way to remove one made to list them.", why: brainwire.Unsupported})
		return
	}
	cwd, err := os.Getwd()
	if err != nil {
		refuse(plainly("The driver has no working folder."))
		return
	}
	made, ended := d.fresh(o, cwd, what)
	if ended != (left{}) {
		refuse(ended)
		return
	}
	efforts, err := o.selectEach(made.SessionID, time.Now().Add(d.effortsWait))
	if errors.Is(err, errAsked) {
		refuse(plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err)))
	} else {
		said(listing{models: listedModels(o.options, efforts)})
	}
	if !d.discard(o, made.SessionID) {
		fmt.Fprintf(d.c.ErrOut, "%s: %s did not say that it removed the empty session its models were listed in\n", d.p.name, d.p.title)
	}
}

// selectEach selects each model the session offers in turn, one it tells of
// meanwhile among them, and reads the efforts it then offers. A model whose
// selection the program refuses, or does not answer, is listed with none, as
// are those after one unanswered and those not selected by `until`.
func (o *oneOff) selectEach(session string, until time.Time) (map[string][]string, error) {
	efforts := map[string][]string{}
	for {
		if o.wait = min(o.wait, time.Until(until)); o.wait <= 0 {
			return efforts, nil
		}
		model := option(o.options, "model")
		if model == nil {
			return efforts, nil
		}
		left := slices.DeleteFunc(model.choices(), func(c choice) bool { _, asked := efforts[c.value]; return asked })
		if len(left) == 0 {
			return efforts, nil
		}
		asked := left[0].value
		efforts[asked] = nil
		m, err := o.call("session/set_config_option", optionParams(session, model.ID, asked))
		if err != nil {
			return efforts, err
		}
		var selected sessionAnswer
		if m.Error == nil && json.Unmarshal(m.Result, &selected) == nil && selected.Options != nil {
			o.options = selected.Options
			efforts[asked] = selectedEfforts(selected.Options)
		}
	}
}

func optionParams(session, id, value string) map[string]any {
	return map[string]any{"sessionId": session, "configId": id, "value": value}
}
