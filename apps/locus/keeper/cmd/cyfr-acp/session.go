// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// What a command asks of the program beside its running session: a listing
// of its models, a check, a removal, the names of the person's servers.
// Each runs a process of its own, beside the driver's loop (apart), and
// leaves none.

// apart runs `work` beside the driver's loop and hands the loop what it
// answers. Close stops it, and returns once it has ended its program.
func (d *driver) apart(work func(stop <-chan struct{}) func() error) error {
	stop, done := make(chan struct{}), make(chan struct{})
	d.stopApart = func() {
		close(stop)
		<-done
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

// printedCap bounds what is read of what a command of the program's prints.
const printedCap = 1 << 20

// printed runs the row's command followed by `words` to its end, within
// `wait` and until `stop`, and answers what it wrote on its output and its
// status, never 0 for one a signal ended.
func (d *driver) printed(stop <-chan struct{}, wait time.Duration, words ...string) ([]byte, int, error) {
	p, err := d.c.Spawn(append(append([]string{}, d.harnessCommand...), words...))
	if err != nil {
		return nil, 0, err
	}
	defer p.Stop()
	deadline := time.After(wait)
	var out []byte
	for {
		select {
		case line := <-p.Lines:
			if line == nil || len(out)+len(line) > printedCap {
				return nil, 0, errors.New("it printed past what CYFR reads")
			}
			out = append(append(out, line...), '\n')
		case <-p.Done:
			return out, p.Status, nil
		case <-deadline:
			return nil, 0, brainwire.ErrUnanswered
		case <-stop:
			return nil, 0, brainwire.ErrUnanswered
		}
	}
}

// errAsked is a program that asked the person something in a command that
// is no turn: it was cancelled, and the command is refused.
var errAsked = errors.New("it asked a question, which CYFR answers for no one")

var (
	errEnded     = errors.New("it ended before it answered")
	errPastBound = errors.New("it wrote a line past its bound")
	errUnoffered = errors.New("it does not offer it")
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
	wait time.Duration
	stop <-chan struct{}
	init initialized
	caps agentCapabilities
	// options are the config options of its session, as the program last
	// answered or told of them, and told says it told of them since it made
	// the session. update, where it is set, reads each session update, and
	// prompting is the session whose prompt a call awaits.
	options   []configOption
	told      bool
	update    func(params json.RawMessage)
	prompting string
	closed    bool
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
	o := &oneOff{p: p, wait: d.answerWait, stop: stop}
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
// own. A question of the program's is cancelled, and a prompt that asked it,
// or that did not answer in time, with it: ACP stops a prompt by its own
// cancel, never by the question's answer. A cancelled one is awaited no
// longer than cleanupWait.
func (o *oneOff) call(method string, params any) (rpc, error) {
	deadline := time.After(o.wait)
	cancel := func() {
		if o.prompting != "" {
			o.p.WriteUnchecked(notification("session/cancel", map[string]any{"sessionId": o.prompting}))
		}
	}
	o.n++
	if err := o.p.Write(request(o.n, method, params)); err != nil {
		return rpc{}, errors.New("it ended before it was asked")
	}
	asked := false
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
					asked, deadline = true, time.After(min(o.wait, cleanupWait))
					cancel()
				}
				o.p.WriteUnchecked(cancelledLine(m))
			default:
				o.heard(m)
			}
		case <-o.p.Done:
			return rpc{}, errEnded
		case <-deadline:
			if asked {
				return rpc{}, errAsked
			}
			cancel()
			return rpc{}, brainwire.ErrUnanswered
		case <-o.stop:
			cancel()
			return rpc{}, brainwire.ErrUnanswered
		}
	}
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
			o.options, o.told = options, true
		}
		if o.update != nil {
			o.update(m.Params)
		}
	}
}

// offering is the session's option of `category` that lists `value`. A
// program may make a session before it has read its folder, and tell of what
// it found there after (offerWait): until it has told, the value is awaited
// to `stop`, and from then for `wait` more, after which it is not offered.
func (o *oneOff) offering(category, value string, wait time.Duration) (*configOption, error) {
	var over <-chan time.Time
	for {
		if on := offering(o.options, category, value); on != nil {
			return on, nil
		}
		if o.told && over == nil {
			over = time.After(wait)
		}
		select {
		case line := <-o.p.Lines:
			var m rpc
			switch {
			case line == nil:
				return nil, errPastBound
			case json.Unmarshal(line, &m) != nil:
			case asksPerson(m.Method) && len(m.ID) > 0:
				o.p.WriteUnchecked(cancelledLine(m))
				return nil, errAsked
			default:
				o.heard(m)
			}
		case <-o.p.Done:
			return nil, errEnded
		case <-over:
			return nil, errUnoffered
		case <-o.stop:
			return nil, brainwire.ErrUnanswered
		}
	}
}

// listed says whether the program lists the session, among those of the
// folder `cwd` or, for "", among all it has. Only a listing read to its last
// page says it does not.
func (o *oneOff) listed(session, cwd string) (bool, error) {
	seen, deadline := map[string]bool{}, time.Now().Add(o.wait)
	for cursor := ""; ; {
		m, err := o.call("session/list", listParams(cwd, cursor))
		if err == nil && m.Error != nil {
			err = errors.New("it refused to list its sessions")
		}
		if err != nil {
			return false, err
		}
		here, next, err := readPage(m.Result, session)
		if err != nil || here || next == "" {
			return here, err
		}
		if seen[next] || time.Now().After(deadline) {
			return false, errPages
		}
		seen[next], cursor = true, next
	}
}

var errPages = errors.New("its listing of its sessions had no end CYFR could read")

func listParams(cwd, cursor string) map[string]any {
	params := map[string]any{}
	if cwd != "" {
		params["cwd"] = cwd
	}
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

// cleanupWait bounds each request of a removal of a session a command made
// for itself, and removalWait the whole of one by the program's own command:
// it is removed though the command's time is over or it was stopped.
const (
	cleanupWait = 3 * time.Second
	removalWait = 9 * time.Second
)

// discard removes a session a command made for itself in the folder `cwd`,
// however the command ended, and says whether the program then shows it
// gone: by the profile's own removal, once the program that made it has
// ended, or by its delete and its listing of that folder.
func (d *driver) discard(o *oneOff, session, cwd string) bool {
	if d.p.forget != nil {
		o.close()
		stop, over := within(removalWait, nil)
		defer over()
		return d.p.forget(d, stop, session) == left{}
	}
	o.stop, o.wait, o.update = nil, cleanupWait, nil
	if m, err := o.call("session/delete", map[string]any{"sessionId": session}); err != nil || !deletes(m) {
		return false
	}
	here, err := o.listed(session, cwd)
	return err == nil && !here
}

// deletes says a session/delete's answer is one of a session deleted:
// ACP's success, or that there is none.
func deletes(m rpc) bool { return m.Error == nil || m.Error.Code == codeNotFound }

// removes says the program has a documented way to remove a session, so that
// one of the driver's own can be made.
func (d *driver) removes(caps agentCapabilities) bool {
	if d.p.forget != nil {
		return !d.before(d.p.forgets)
	}
	return caps.disposable()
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
func (d *driver) models(id string) error {
	running, caps, options := d.running() && !d.signedOut, d.caps, d.answer.Options
	return d.apart(func(stop <-chan struct{}) func() error {
		var models []brainwire.Model
		var ended left
		if running && !d.removes(caps) {
			models = listedModels(options, map[string][]string{current(options, "model"): selectedEfforts(options)})
		} else {
			models, ended = d.sessionModels(stop)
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

// sessionModels are the models a disposable session offers in the driver's
// folder, whose configuration names them, each with the efforts it offers
// once selected. A session the program would keep is not made.
func (d *driver) sessionModels(stop <-chan struct{}) ([]brainwire.Model, left) {
	const what = "list its models"
	o, err := d.open(stop)
	if err != nil {
		return nil, plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err))
	}
	defer o.close()
	if !d.removes(o.caps) {
		return nil, left{words: d.p.title + " lists its models in a session alone, and has no documented way to remove one made to list them.", why: brainwire.Unsupported}
	}
	cwd, err := os.Getwd()
	if err != nil {
		return nil, plainly("The driver has no working folder.")
	}
	made, ended := d.fresh(o, cwd, what)
	if ended != (left{}) {
		return nil, ended
	}
	efforts, err := o.selectEach(made.SessionID)
	if !d.discard(o, made.SessionID, cwd) {
		return nil, unproven(d.p.title + " did not show the session it listed its models in as removed, so an empty one may still be there.")
	}
	if errors.Is(err, errAsked) {
		return nil, plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err))
	}
	return listedModels(o.options, efforts), left{}
}

// selectEach selects each model the session offers in turn, one it tells of
// meanwhile among them, and reads the efforts it then offers. A model whose
// selection the program refuses, or does not answer, is listed with none, as
// are those after one unanswered.
func (o *oneOff) selectEach(session string) (map[string][]string, error) {
	efforts := map[string][]string{}
	for {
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

// ---------------------------------------------------------------------------
// The check

// checkMessage is the one short message a check sends.
const checkMessage = "Reply with the single word OK."

// checkWait bounds a check from its start to its answer: with the removal
// after it (cleanupWait for the delete, twice that for its listing) and the
// program's end (brainwire's Process.Stop, 5 s) it stays inside the wire's
// check_wait_ms.
const checkWait = 34 * time.Second

// check asks one short question of `model`, the program's default when it
// is "", in a disposable session in a folder of its own whose configuration
// leaves its mode no tool.
func (d *driver) check(id, model string) error {
	if d.p.checks == nil {
		return d.c.RefuseAs(id, brainwire.Unsupported, d.p.title+" has no documented way to answer CYFR's check with no tool to run and nothing kept.")
	}
	return d.apart(func(stop <-chan struct{}) func() error {
		stop, over := within(d.checkWait, stop)
		defer over()
		ended := d.checked(stop, model)
		return func() error { return d.answerWith(id, ended, brainwire.NewEvent("ready").Set("id", id)) }
	})
}

// within closes its channel once `wait` has passed or `stop` closes.
func within(wait time.Duration, stop <-chan struct{}) (<-chan struct{}, func()) {
	out, done := make(chan struct{}), make(chan struct{})
	timer := time.NewTimer(wait)
	go func() {
		defer timer.Stop()
		select {
		case <-timer.C:
			close(out)
		case <-stop:
			close(out)
		case <-done:
		}
	}()
	return out, func() { close(done) }
}

func (d *driver) checked(stop <-chan struct{}, model string) left {
	const what = "answer CYFR's check"
	folder, err := os.MkdirTemp("", "cyfr-check-")
	if err != nil {
		return plainly("A folder for CYFR's check could not be made.")
	}
	defer os.RemoveAll(folder)
	for name, content := range d.p.checks.files {
		path := filepath.Join(folder, name)
		if errors.Join(os.MkdirAll(filepath.Dir(path), 0o700), os.WriteFile(path, []byte(content), 0o600)) != nil {
			return plainly("A folder for CYFR's check could not be made.")
		}
	}
	o, err := d.open(stop)
	if err != nil {
		return plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err))
	}
	defer o.close()
	if !d.removes(o.caps) {
		return left{words: d.p.title + " has no documented way to remove the session of a check.", why: brainwire.Unsupported}
	}
	made, ended := d.fresh(o, folder, what)
	if ended != (left{}) {
		return ended
	}
	ended = d.asked(o, made, model)
	if !d.discard(o, made.SessionID, folder) {
		return unproven(d.p.title + " did not show the session of CYFR's check as removed, so it may still be there.")
	}
	return ended
}

// asked asks the check's question in the session `made`: answered only by a
// turn that ended well, said something, ran nothing, and was the model's
// asked from its start to its end.
func (d *driver) asked(o *oneOff, made sessionAnswer, model string) left {
	const what = "answer CYFR's check"
	set := func(category, value string) left {
		on, err := o.offering(category, value, d.offerWait)
		switch {
		case errors.Is(err, errUnoffered):
			return plainly(fmt.Sprintf("%s does not offer the %s of CYFR's check, so it was not sent.", d.p.title, category))
		case err != nil:
			return plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err))
		}
		m, err := o.call("session/set_config_option", optionParams(made.SessionID, on.ID, value))
		switch {
		case err != nil:
			return plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err))
		case m.Error != nil:
			return plainly(brainwire.Reason(fmt.Sprintf("%s refused the %s of CYFR's check", d.p.title, category), []byte(m.Error.Message)))
		}
		var set sessionAnswer
		if json.Unmarshal(m.Result, &set) != nil || current(set.Options, category) != value {
			return plainly(fmt.Sprintf("%s did not take the %s of CYFR's check, so it was not sent.", d.p.title, category))
		}
		o.options = set.Options
		return left{}
	}
	if ended := set("mode", d.p.checks.mode); ended != (left{}) {
		return ended
	}
	// The mode is the check's folder's own, so a program that lists it has
	// told of all it read there.
	o.told = true
	if model != "" {
		if ended := set("model", model); ended != (left{}) {
			return ended
		}
	}
	model = current(o.options, "model")
	var said strings.Builder
	ran, moved := false, false
	o.update = func(params json.RawMessage) {
		var n struct {
			Session string `json:"sessionId"`
			Update  struct {
				Kind    string          `json:"sessionUpdate"`
				Content json.RawMessage `json:"content"`
			} `json:"update"`
		}
		if json.Unmarshal(params, &n) != nil || n.Session != made.SessionID {
			return
		}
		switch n.Update.Kind {
		case "agent_message_chunk":
			said.WriteString(chunkText(n.Update.Content))
		case "tool_call", "tool_call_update":
			ran = true
		case "config_option_update":
			moved = moved || current(o.options, "model") != model || current(o.options, "mode") != d.p.checks.mode
		}
	}
	o.prompting = made.SessionID
	m, err := o.call("session/prompt", map[string]any{"sessionId": made.SessionID, "prompt": []any{textBlock(checkMessage)}})
	o.prompting = ""
	var result promptResult
	switch {
	case err != nil:
		return plainly(fmt.Sprintf("%s did not %s: %v.", d.p.title, what, err))
	case m.Error != nil:
		return plainly(brainwire.Reason(errorSentence(d.p, m.Error, time.Now()), []byte(m.Error.Message)))
	case ran:
		return plainly(d.p.title + " tried to run a tool to answer CYFR's check, so its answer does not count.")
	case moved:
		return plainly(d.p.title + " answered CYFR's check with another model than the one asked.")
	case json.Unmarshal(m.Result, &result) != nil || result.StopReason != "end_turn" || strings.TrimSpace(said.String()) == "":
		return plainly(d.p.title + " ended CYFR's check with no answer.")
	}
	return left{}
}

// ---------------------------------------------------------------------------
// The removal

// forget removes the session `session` by the program's documented way, and
// nothing else. The session the program runs now is not removed: the
// program would go on writing it.
func (d *driver) forget(id, session string) error {
	if d.h != nil && (d.session == session || d.starting != nil && d.starting.session == session) {
		return d.c.Refuse(id, "That session runs now; it is closed before it is forgotten.")
	}
	remove := d.p.forget
	if remove == nil {
		remove = deleted
	}
	return d.apart(func(stop <-chan struct{}) func() error {
		ended := remove(d, stop, session)
		return func() error {
			return d.answerWith(id, ended, brainwire.NewEvent("forgot").Set("id", id).Set("session", session))
		}
	})
}

func (d *driver) unremovable() left {
	return left{words: d.p.title + " has no documented way to remove a session at the version installed, so it keeps its own copy.", why: brainwire.Unsupported}
}

// deleted removes a session by ACP's session/delete, which succeeds on one
// already absent, and proves it by the program's own listing of every
// session it has: both, since a session the listing lacks was not removed
// by a delete that failed. A delete the program refused is a plain refusal
// once the listing shows the session still there, since nothing was done.
func deleted(d *driver, stop <-chan struct{}, session string) left {
	o, err := d.open(stop)
	if err != nil {
		return plainly(fmt.Sprintf("%s did not start to remove the session: %v.", d.p.title, err))
	}
	defer o.close()
	if !o.caps.disposable() {
		return d.unremovable()
	}
	m, err := o.call("session/delete", map[string]any{"sessionId": session})
	switch {
	case err != nil:
		return unproven(fmt.Sprintf("%s did not answer the session's removal, so it may still be there: %v.", d.p.title, err))
	case m.Error != nil && m.Error.Code == codeSignIn:
		return left{signedOut: true}
	}
	here, err := o.listed(session, "")
	switch {
	case err == nil && !here && deletes(m):
		return left{}
	case err == nil && here && !deletes(m):
		return plainly(d.p.title + " refused to remove the session, and it is still there.")
	}
	return unproven(d.p.title + " did not show the session as removed, so it may still be there.")
}

// agyForget removes a session with its sub-agents by the program's own
// command (agyRemoval), and proves it by a new server that has none: one
// that had it open goes on answering for it. The command is run only on a
// session the server says it has, so one already absent is not asked for.
func agyForget(d *driver, stop <-chan struct{}, session string) left {
	if d.before(d.p.forgets) {
		return d.unremovable()
	}
	// The command also takes a prefix of an id, and flags: a full id alone
	// reaches it.
	if !brainwire.IsUUID(session) {
		return plainly("That names no session of " + d.p.title + "'s.")
	}
	const still = " did not show the session as removed, so it may still be there"
	here, ended := d.has(stop, session)
	if ended != (left{}) || !here {
		return ended
	}
	_, status, err := d.printed(stop, d.answerWait, slices.Concat(agyRemoval, []string{session})...)
	switch {
	case errors.Is(err, brainwire.ErrNotStarted):
		return plainly(d.p.title + " did not start to remove the session.")
	case err != nil:
		return unproven(fmt.Sprintf("%s%s: %v.", d.p.title, still, err))
	}
	if here, ended = d.has(stop, session); ended != (left{}) {
		return unproven(d.p.title + still + ".")
	}
	if here {
		return plainly(fmt.Sprintf("%s did not remove the session, which is still there (its command ended with status %d); it passes over one that is open.", d.p.title, status))
	}
	return left{}
}

// has says whether a new process of the program has the session: one it
// lists or loads, since it lists none before its first prompt; and it has
// not one its whole listing lacks and that it will not load either, by its
// code for a resource it lacks, of the one asked for. An answer that names
// another session, or one that is neither, settles nothing.
func (d *driver) has(stop <-chan struct{}, session string) (bool, left) {
	o, err := d.open(stop)
	if err != nil {
		return false, plainly(fmt.Sprintf("%s did not start to remove the session: %v.", d.p.title, err))
	}
	defer o.close()
	here, err := o.listed(session, "")
	if err == nil && here {
		return true, left{}
	}
	unlisted := err == nil
	cwd, _ := os.Getwd()
	m, err := o.call("session/load", map[string]any{"sessionId": session, "cwd": cwd, "mcpServers": []any{}})
	switch {
	case err != nil:
		return false, plainly(fmt.Sprintf("%s did not say whether it has the session: %v.", d.p.title, err))
	case m.Error == nil:
		return true, left{}
	case m.Error.Code == codeSignIn:
		return false, left{signedOut: true}
	case unlisted:
		if missing, named := m.Error.notFound(); missing && (named == "" || named == session) {
			return false, left{}
		}
	}
	return false, plainly(d.p.title + " did not say whether it has the session, so it was not removed.")
}

// ---------------------------------------------------------------------------
// The person's servers

// relayServer is the name CYFR's server takes when no server of the
// person's takes it.
const relayServer = "cyfr"

// openCodeUnnamed are the characters OpenCode replaces with `_` in a tool's
// name: all but letters, digits, `_` and `-` (its MCP servers page, Names).
var openCodeUnnamed = regexp.MustCompile(`[^A-Za-z0-9_-]`)

// openCodeName is a server's or a tool's name as OpenCode spells it in the
// name of a tool, `<server>_<tool>`.
func openCodeName(name string) string { return openCodeUnnamed.ReplaceAllString(name, "_") }

// serverFor is the name CYFR's server takes beside the servers `listed`,
// compared as OpenCode spells a tool's name, its server's and the tool's
// joined with `_` (openCodeName): one no listed server's spelling equals,
// and none begins with followed by `_` or is the start of, so that no tool
// of a person's server is spelled as one of CYFR's.
func serverFor(listed []string) string {
	taken := func(name string) bool {
		ours := openCodeName(name)
		for _, other := range listed {
			theirs := openCodeName(other)
			if theirs == ours || strings.HasPrefix(theirs, ours+"_") || strings.HasPrefix(ours, theirs+"_") {
				return true
			}
		}
		return false
	}
	name := relayServer
	for n := 2; taken(name); n++ {
		name = fmt.Sprintf("%s-%d", relayServer, n)
	}
	return name
}

// personsServers are the names of the servers in the program's own
// configuration, as it prints it. A program that prints none the driver can
// read is started with no session, since no name is then known to leave the
// person's servers theirs.
func (d *driver) personsServers(stop <-chan struct{}) ([]string, error) {
	out, status, err := d.printed(stop, d.answerWait, d.p.binds.servers...)
	if err != nil {
		return nil, err
	}
	names, ok := d.p.binds.names(out)
	if status != 0 || !ok {
		return nil, errors.New("it printed no configuration CYFR reads")
	}
	return names, nil
}
