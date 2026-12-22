// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// allowCYFRsServer settles Claude Code's own asking before a call of CYFR's
// own tool server by its documented allow rule for that server's tools alone
// (bind), since CYFR's gate asks the person for such a call itself. Without
// it each such call is a question to the person like any other.
const allowCYFRsServer = true

const (
	driverName = "cyfr-claude-code"
	// The stops an idle names.
	stopEndTurn   = "end_turn"
	stopLimit     = "limit"
	stopCancelled = "cancelled"
	stopError     = "error"
)

// answerWait bounds Claude Code's answer to a start, CYFR's tools reaching
// it included, and to a listing or a removal: a session opens within a
// second (measured), and a program's first start may fetch what it needs.
// checkWait bounds a check's answer, which with its end is within the
// wire's check_wait_ms, and askedWait the end of a turn stopped for a
// question. Vars, so a test can shorten them.
var (
	answerWait = 150 * time.Second
	checkWait  = 40 * time.Second
	askedWait  = 3 * time.Second
)

type post struct{ id, work string }

// starting is a start the bridge has not opened yet, or whose tools have not
// reached Claude Code yet (`opened` and `bound`).
type starting struct {
	session string
	resume  bool
	pending []string
	opened  *reply
	bound   bool
}

type driver struct {
	// home is the row's folder.
	home       string
	command    []string
	c          *brainwire.Conn
	socketName string

	inbox chan func() error
	sock  *toolsock.Server
	// aside is the bridge of a listing, a check or a removal, and closed
	// says the driver takes no more of one's answer.
	aside  *aside
	closed chan struct{}

	h        *brainwire.Process
	starting *starting
	// due is when what the driver waits on is overdue: a start, or the end
	// of a turn stopped for a question; zero for nothing.
	due     time.Time
	gen     uint64
	session string
	listing []listedModel
	tools   []brainwire.Tool
	// server is the name CYFR's server has in the session, "" for none, and
	// listed that the tools reached Claude Code through it.
	server string
	listed bool
	// asked is a question Claude Code put to the person: the driver only
	// waits for its turn's end.
	asked bool
	// waiting are the questions carried and not yet answered or withdrawn,
	// by their wire id, questions counts them, and replies are the replies
	// given to the program and not yet taken, by the bridge's id.
	waiting   map[string]*question
	questions int
	replies   map[string]string
	// admitted is the work the session was given last, "" for none: a post is
	// of it or is refused.
	admitted string

	// What the native turns under way name: each post by its uuid, whether a
	// turn is under way, its work and its message, and Claude Code's own tools
	// running. A post written while none is starts one, so a call of its that
	// comes through the socket before the turn's first message is of its work.
	posts    map[string]post
	turning  bool
	turnWork string
	message  string
	own      map[string]string
	results  int
	// errKind and errWords are of the errored message of the turn under way,
	// and limit the limit Claude Code last said in it was reached.
	errored  bool
	errKind  string
	errWords string
	limit    *rateLimit
	spent    ledger
}

func newDriver(command []string, c *brainwire.Conn, home string) brainwire.Driver {
	return &driver{
		home:       home,
		command:    command,
		c:          c,
		socketName: toolsock.Name,
		inbox:      make(chan func() error),
		closed:     make(chan struct{}),
		posts:      map[string]post{},
		waiting:    map[string]*question{},
		replies:    map[string]string{},
		own:        map[string]string{},
	}
}

// ---------------------------------------------------------------------------
// Commands

func (d *driver) Process() *brainwire.Process { return d.h }

func (d *driver) Inbox() <-chan func() error { return d.inbox }

func (d *driver) Deadline() <-chan time.Time {
	if d.due.IsZero() {
		return nil
	}
	return time.After(time.Until(d.due))
}

func (d *driver) Expired() error {
	if d.asked {
		return askedEnd()
	}
	return brainwire.Fail(1, brainwire.WhyUnanswered, fmt.Sprintf("Claude Code did not answer its start in time (%s)", answerWait))
}

func askedEnd() error {
	return brainwire.Fail(1, brainwire.WhyAsked, "Claude Code asked the person something, which was answered nothing")
}

func (d *driver) Command(t string, members map[string]json.RawMessage) error {
	str := func(name string) string { return brainwire.Str(members, name) }
	switch t {
	case "start":
		return d.start(members, str)
	case "work":
		return d.work(str("id"), str("work"))
	case "post":
		return d.post(str("id"), str("work"), members)
	case "answer":
		var isError bool
		_ = json.Unmarshal(members["is_error"], &isError)
		return d.answer(str("id"), str("ask"), str("content"), isError)
	case "models":
		return d.models(str("id"))
	case "check":
		return d.check(str("id"), str("model"))
	case "reply":
		return d.reply(brainwire.ReadReply(members))
	case "forget":
		return d.forget(str("id"), str("session"))
	}
	return brainwire.Fail(2, brainwire.WhyBroken, "a command of no kind")
}

// claude is the absolute path of the person's own Claude Code, which is all
// the bridge is given to run: a row's command of more than its path names
// something the driver does not start.
func (d *driver) claude() (string, error) {
	if len(d.command) != 1 {
		return "", errors.New("the row's command is not Claude Code alone")
	}
	path, err := exec.LookPath(d.command[0])
	if err != nil {
		return "", err
	}
	return filepath.Abs(path)
}

func (d *driver) start(members map[string]json.RawMessage, str func(string) string) error {
	// A bridge that said a session is gone ends by itself; a start after its
	// `gone` waits for that end.
	if d.h != nil && d.h.Expected {
		d.stop()
	}
	if d.h != nil {
		return brainwire.Fail(2, brainwire.WhyBroken, "a start while a session runs")
	}
	var config brainwire.Config
	var pending []string
	d.tools = nil
	_ = json.Unmarshal(members["tools"], &d.tools)
	_ = json.Unmarshal(members["config"], &config)
	_ = json.Unmarshal(members["gen"], &d.gen)
	_ = json.Unmarshal(members["pending"], &pending)
	access, listed := brainwire.Choose(accessChoices, config.Access)
	if !listed {
		return brainwire.Fail(2, brainwire.WhyUnfit, "the start names an access CYFR does not run Claude Code with")
	}
	claude, err := d.claude()
	if err != nil {
		return brainwire.Fail(1, brainwire.WhyUnrunnable, err.Error())
	}
	if len(d.tools) > 0 {
		if d.sock, err = toolsock.Serve(d.socketName, d.inbox, d); err != nil {
			return brainwire.Fail(1, brainwire.WhyUnrunnable, "CYFR's tool socket could not be bound: "+err.Error())
		}
	}
	s := &starting{session: str("session"), pending: pending}
	s.resume = s.session != ""
	if !s.resume {
		s.session = brainwire.NewUUID()
	}
	uuids := make([]string, len(pending))
	for i, id := range pending {
		uuids[i] = brainwire.PostUUID(id)
	}
	packs := brainwire.Packs()
	if packs == nil {
		packs = []string{}
	}
	h, err := d.c.Spawn(bridgeArgv(d.home))
	if err != nil {
		return brainwire.Fail(1, brainwire.WhyUnrunnable, "")
	}
	d.h, d.starting, d.due = h, s, time.Now().Add(answerWait)
	d.spent = ledger{known: !s.resume}
	return d.h.Write(job(map[string]any{
		"op": "start", "claude": claude, "session": s.session, "resume": s.resume, "model": config.Model, "effort": config.Effort,
		"mode": access.Native, "system": str("system"), "packs": packs, "pending": uuids,
	}))
}

func (d *driver) running() bool {
	return d.h != nil && d.starting == nil && !d.h.Expected && !d.asked
}

func (d *driver) work(id, work string) error {
	if !d.running() {
		return d.c.Refuse(id, "No session runs: a work follows a start.")
	}
	d.admitted = work
	return d.c.Accept(id)
}

func (d *driver) post(id, work string, members map[string]json.RawMessage) error {
	if !d.running() {
		return d.c.Refuse(id, "No session runs: a post follows a start.")
	}
	if work != d.admitted {
		return d.c.Refuse(id, "This post is of a work the session was not given.")
	}
	var content, context []brainwire.Block
	_ = json.Unmarshal(members["content"], &content)
	_ = json.Unmarshal(members["context"], &context)
	uuid := brainwire.PostUUID(id)
	d.posts[uuid] = post{id: id, work: work}
	if !d.turning {
		d.turning, d.turnWork = true, work
	}
	if err := d.h.Write(job(map[string]any{"op": "post", "uuid": uuid, "content": append(apiBlocks(context), apiBlocks(content)...)})); err != nil {
		return err
	}
	return d.c.Accept(id)
}

func (d *driver) answer(id, ask, content string, isError bool) error {
	if d.sock != nil {
		held, written := d.sock.Answer(ask, bounded(content), isError)
		switch {
		case written:
			return d.c.Accept(id)
		case held:
			return d.c.Refuse(id, "Claude Code no longer waits for this call.")
		}
	}
	return d.c.Refuse(id, "Claude Code holds no call of that id.")
}

// models answers with the running session's listing, or a query's of its own
// when none runs.
func (d *driver) models(id string) error {
	if d.h != nil {
		if !d.running() {
			return d.c.Refuse(id, "Claude Code is starting: its models are listed once it has started.")
		}
		return d.emitModels(id, d.listing)
	}
	return d.ask(map[string]any{"op": "models"}, answerWait, func(r *reply, err error) error {
		switch {
		case err != nil:
			return d.c.Refuse(id, brainwire.Reason("Claude Code did not list its models", []byte(err.Error())))
		case r.T != "models":
			return d.c.Refuse(id, brainwire.Reason("Claude Code did not list its models", []byte(r.Words)))
		}
		return d.emitModels(id, r.Models)
	})
}

func (d *driver) emitModels(id string, listing []listedModel) error {
	models := []brainwire.Model{}
	for _, m := range listing {
		models = brainwire.AppendModel(models, m.Value, m.DisplayName, m.Efforts)
	}
	return d.c.Emit(brainwire.NewEvent("models").Set("id", id).Set("models", models).Set("access", accessChoices))
}

func (d *driver) check(id, model string) error {
	return d.ask(map[string]any{"op": "check", "model": model, "prompt": checkPrompt}, checkWait, func(r *reply, err error) error {
		failed := "Claude Code did not answer CYFR's check"
		switch {
		case err != nil:
			return d.c.Refuse(id, brainwire.Reason(failed, []byte(err.Error())))
		case r.T == "asked":
			return d.c.Refuse(id, "Claude Code asked something instead of answering CYFR's check, so the check was stopped.")
		case r.T != "checked":
			return d.c.Refuse(id, brainwire.Reason(failed, []byte(r.Words)))
		}
		if reason := r.failing(); reason != "" {
			return d.c.Refuse(id, reason)
		}
		return d.c.Emit(brainwire.NewEvent("ready").Set("id", id))
	})
}

// forget asks for the SDK's own removal of the session, and says it is
// forgotten once the bridge has found the session nowhere. What the removal
// leaves, plans and the session's environment folder, is the declaration's
// (`leaves`).
func (d *driver) forget(id, session string) error {
	if d.h != nil && (session == d.session || d.starting != nil && session == d.starting.session) {
		return d.c.Refuse(id, "The session runs, so it is not removed.")
	}
	return d.ask(map[string]any{"op": "forget", "session": session}, answerWait, func(r *reply, err error) error {
		// Its bridge fails only before the removal is asked for.
		if errors.Is(err, brainwire.ErrNotStarted) || err == nil && r.T == "failed" {
			return d.c.Refuse(id, "Claude Code could not be asked, so the session was not removed.")
		}
		if err != nil || r.T != "forgot" {
			return d.c.RefuseAs(id, brainwire.Uncertain, "Claude Code did not confirm that the session was removed.")
		}
		return d.c.Emit(brainwire.NewEvent("forgot").Set("id", id).Set("session", session))
	})
}

// ---------------------------------------------------------------------------
// A bridge beside the session

// aside is a bridge that does one job apart from the loop: stop ends it, and
// ended is closed once nothing of it runs.
type aside struct{ stop, ended chan struct{} }

// ask runs one job in a bridge of its own and hands its one answer, or why
// there is none, to `done` in the loop once the bridge has ended.
func (d *driver) ask(work map[string]any, bound time.Duration, done func(*reply, error) error) error {
	claude, err := d.claude()
	if err != nil {
		fmt.Fprintf(d.c.ErrOut, "%s: %v\n", driverName, err)
		return done(nil, brainwire.ErrNotStarted)
	}
	work["claude"] = claude
	h, err := d.c.Spawn(bridgeArgv(d.home))
	if err != nil {
		return done(nil, err)
	}
	a := &aside{stop: make(chan struct{}), ended: make(chan struct{})}
	d.aside = a
	h.WriteUnchecked(job(work))
	go func() {
		r, err := oneReply(h, bound, a.stop)
		h.Stop()
		close(a.ended)
		select {
		case d.inbox <- func() error { d.aside = nil; return done(r, err) }:
		case <-d.closed:
		}
	}()
	return nil
}

func oneReply(h *brainwire.Process, bound time.Duration, stop <-chan struct{}) (*reply, error) {
	overdue := time.After(bound)
	for {
		select {
		case line := <-h.Lines:
			var r reply
			if line == nil || json.Unmarshal(line, &r) != nil {
				return nil, errors.New("its answer did not read")
			}
			return &r, nil
		case <-h.Done:
			return nil, errors.New("it ended before it answered")
		case <-overdue:
			return nil, errors.New("it did not answer in time")
		case <-stop:
			return nil, errors.New("it was stopped")
		}
	}
}

// ---------------------------------------------------------------------------
// The session's bridge

func (d *driver) Line(line []byte) error {
	if line == nil {
		return brainwire.Fail(1, brainwire.WhyUnreadable, "a line of the bridge's past its bound")
	}
	var r reply
	if json.Unmarshal(line, &r) != nil {
		return brainwire.Fail(1, brainwire.WhyUnreadable, "a line of the bridge's that does not read")
	}
	switch r.T {
	case "opened":
		return d.opened(&r)
	case "bound":
		return d.bound(&r)
	case "gone":
		d.h.Expected = true
		d.starting, d.due = nil, time.Time{}
		d.closeSocket()
		return d.c.Emit(brainwire.NewEvent("gone"))
	case "unopened":
		why := brainwire.WhyRefused
		if d.starting != nil && d.starting.resume {
			why = brainwire.WhyUncertain
		}
		return brainwire.Fail(1, why, "Claude Code did not open the session: "+r.Words)
	case "question":
		var a asking
		if json.Unmarshal(line, &a) != nil {
			return brainwire.Fail(1, brainwire.WhyUnreadable, "a question of the bridge's that does not read")
		}
		return d.question(a)
	case "answered":
		return d.answered(r.ID, r.Gone)
	case "withdrawn":
		return d.withdrawn(r.ID)
	case "failed":
		return brainwire.Fail(1, brainwire.WhyEnded, r.Words)
	case "message":
		return d.sdkMessage(r.Message)
	}
	return nil
}

func (d *driver) opened(r *reply) error {
	if d.starting == nil {
		return nil
	}
	d.starting.opened = r
	if len(d.tools) == 0 {
		return d.started()
	}
	// Without the person's servers listed, no name is known not to be theirs.
	if r.Servers == nil {
		return brainwire.Fail(1, brainwire.WhyServersUnlisted, "Claude Code did not list its MCP servers, so no name for CYFR's could be chosen beside the person's own")
	}
	d.server = serverFor(r.Servers)
	return d.h.Write(job(map[string]any{"op": "bind", "name": d.server, "command": stubBinary, "args": []string{"--socket", d.socketName},
		"allow": allowCYFRsServer}))
}

// bound says that the server set under CYFR's name is the one the driver
// set, connected, and holds the start's tools and no other.
func (d *driver) bound(r *reply) error {
	if d.starting == nil {
		return nil
	}
	want := make([]string, len(d.tools))
	for i, t := range d.tools {
		want[i] = t.Name
	}
	slices.Sort(want)
	if len(r.Bound) != 1 || !r.Bound[0].ours(want) {
		return brainwire.Fail(1, brainwire.WhyUnanswered, fmt.Sprintf("CYFR's tools did not reach Claude Code: %s%v", r.Words, r.Bound))
	}
	d.starting.bound = true
	return d.started()
}

// started answers the start once the session is open and its tools, when it
// has any, are both bound and read through the socket.
func (d *driver) started() error {
	s := d.starting
	if s == nil || s.opened == nil || len(d.tools) > 0 && !(s.bound && d.listed) {
		return nil
	}
	d.starting, d.due = nil, time.Time{}
	d.session, d.listing = s.session, s.opened.Models
	held := []string{}
	for _, id := range s.pending {
		if slices.Contains(s.opened.Held, brainwire.PostUUID(id)) {
			held = append(held, id)
		}
	}
	return d.c.Emit(brainwire.NewEvent("started").Set("session", s.session).Set("fresh", !s.resume).Set("held", held).
		SetOptional("version", d.c.Version()))
}

// ---------------------------------------------------------------------------
// The SDK's messages

func (d *driver) sdkMessage(raw json.RawMessage) error {
	var m sdkMessage
	if json.Unmarshal(raw, &m) != nil {
		return nil
	}
	if d.asked {
		// The stopped turn's own words are nobody's answer: only what it spent
		// is said, and then why the driver ends.
		if m.Type != "result" {
			return nil
		}
		if err := d.usage(m, d.workOf(m.UserMessageIDs)); err != nil {
			return err
		}
		return askedEnd()
	}
	switch m.Type {
	case "system":
		if m.Subtype == "init" {
			d.turning, d.turnWork = true, d.workOf(m.UserMessageIDs)
			d.spent.model = m.Model
			// A limit is the turn's that reports it.
			d.limit = nil
			return d.stillAlone(m.Servers)
		}
	case "stream_event":
		if m.main() {
			return d.streamEvent(m)
		}
	case "assistant":
		if m.main() {
			return d.assistant(m)
		}
	case "user":
		if m.main() {
			return d.toolResults(m.Message)
		}
	case "rate_limit_event":
		d.limit = reached(m.RateLimitInfo)
	case "result":
		return d.result(m)
	}
	return nil
}

// stillAlone ends the session when a server that is not CYFR's has come to
// take its name, since the calls allowed by that name are CYFR's alone.
func (d *driver) stillAlone(servers []sessionServer) error {
	if d.server == "" {
		return nil
	}
	var others []string
	for _, s := range servers {
		if s.Name != d.server || s.Source != "dynamic" {
			others = append(others, s.Name)
		}
	}
	if nameTaken(d.server, others) {
		return brainwire.Fail(1, brainwire.WhyServersUnlisted, "an MCP server of the person's now has the name of CYFR's")
	}
	return nil
}

func (d *driver) streamEvent(m sdkMessage) error {
	var e struct {
		Type    string `json:"type"`
		Message struct {
			ID string `json:"id"`
		} `json:"message"`
		Delta struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"delta"`
	}
	if json.Unmarshal(m.Event, &e) != nil {
		return nil
	}
	if len(m.UserMessageIDs) > 0 {
		d.turnWork = d.workOf(m.UserMessageIDs)
	}
	switch {
	case e.Type == "message_start" && brainwire.IsID(e.Message.ID):
		d.message = e.Message.ID
	case e.Type == "content_block_delta" && e.Delta.Type == "text_delta" && e.Delta.Text != "":
		return d.c.EmitText(brainwire.NewEvent("text").Set("gen", d.gen).SetOptional("work", d.turnWork).Set("message", d.messageID("")), "delta", e.Delta.Text)
	}
	return nil
}

// startOwn shows the start of the harness's own tool, the run `id`, with
// what its input shows it runs: its `command`, else the `file_path` it
// acts on, else the input. Only its input is read: its result can carry
// whole files (`tool_use_result`), so an end says nothing more.
func (d *driver) startOwn(id, name string, input json.RawMessage) error {
	return d.c.Emit(brainwire.NewEvent("own").Set("gen", d.gen).SetOptional("work", d.turnWork).Set("call", brainwire.CallID(id)).
		Set("name", name).Set("kind", ownKind(name)).Set("phase", "start").SetOptional("detail", brainwire.InputDetail(input, "command", "file_path")))
}

// ownKinds are the wire's kinds of Claude Code's own tools, by name
// (`own.kind`); any other, an MCP server's included, is other.
var ownKinds = map[string]string{
	"Read": brainwire.KindRead, "NotebookRead": brainwire.KindRead,
	"Edit": brainwire.KindEdit, "MultiEdit": brainwire.KindEdit, "Write": brainwire.KindEdit, "NotebookEdit": brainwire.KindEdit,
	"Bash": brainwire.KindRun, "BashOutput": brainwire.KindRun, "KillShell": brainwire.KindRun,
	"Grep": brainwire.KindSearch, "Glob": brainwire.KindSearch, "LS": brainwire.KindSearch,
	"WebFetch": brainwire.KindFetch, "WebSearch": brainwire.KindFetch,
}

// ownKind is what a run of Claude Code's tool `name` does as the wire
// names it.
func ownKind(name string) string {
	if kind, ok := ownKinds[name]; ok {
		return kind
	}
	return brainwire.KindOther
}

// messageID is a native message's id, or the driver's own name for one
// the harness named none for.
func (d *driver) messageID(id string) string {
	if brainwire.IsID(id) {
		return id
	}
	if brainwire.IsID(d.message) {
		return d.message
	}
	return "message-" + d.c.Boot
}

func (d *driver) assistant(m sdkMessage) error {
	var message struct {
		ID      string `json:"id"`
		Content []struct {
			Type  string          `json:"type"`
			Text  string          `json:"text"`
			ID    string          `json:"id"`
			Name  string          `json:"name"`
			Input json.RawMessage `json:"input"`
		} `json:"content"`
	}
	_ = json.Unmarshal(m.Message, &message)
	if m.Error != "" {
		// An errored message is the harness's own words about its account
		// or its provider: its type and its text are kept for the result
		// that ends the turn, which says them with what the result adds
		// (failure).
		d.errored = true
		d.errKind = errorKind(m.Error)
		var words strings.Builder
		for _, block := range message.Content {
			if block.Type == "text" {
				words.WriteString(block.Text)
			}
		}
		d.errWords = words.String()
		// The error ends the turn for its holder, and its own tools with it.
		d.own = map[string]string{}
		return nil
	}
	var text strings.Builder
	for _, block := range message.Content {
		switch {
		case block.Type == "text":
			text.WriteString(block.Text)
		// A tool named with CYFR's prefix is CYFR's, no other server's
		// beginning with it (stillAlone).
		case block.Type == "tool_use" && block.Name != "" && (d.server == "" || !strings.HasPrefix(block.Name, toolPrefix(d.server))):
			name := ownName(block.Name)
			d.own[block.ID] = name
			if err := d.startOwn(block.ID, name, block.Input); err != nil {
				return err
			}
		}
	}
	if text.Len() == 0 {
		return nil
	}
	return d.c.EmitText(brainwire.NewEvent("said").Set("gen", d.gen).SetOptional("work", d.turnWork).Set("message", d.messageID(message.ID)), "text", text.String())
}

// toolResults ends each own tool a user line carries the result of.
func (d *driver) toolResults(raw json.RawMessage) error {
	var message struct {
		Content []struct {
			Type      string `json:"type"`
			ToolUseID string `json:"tool_use_id"`
		} `json:"content"`
	}
	if json.Unmarshal(raw, &message) != nil {
		return nil
	}
	for _, block := range message.Content {
		name, ok := d.own[block.ToolUseID]
		if block.Type != "tool_result" || !ok {
			continue
		}
		delete(d.own, block.ToolUseID)
		if err := d.c.Emit(brainwire.NewEvent("own").Set("gen", d.gen).SetOptional("work", d.turnWork).Set("call", brainwire.CallID(block.ToolUseID)).
			Set("name", name).Set("kind", ownKind(name)).Set("phase", "end")); err != nil {
			return err
		}
	}
	return nil
}

func (d *driver) usage(m sdkMessage, work string) error {
	result := m.UUID
	d.results++
	if !brainwire.IsID(result) {
		result = fmt.Sprintf("result-%s-%d", d.c.Boot, d.results)
	}
	read, models := d.spent.result(m)
	e := brainwire.NewEvent("usage").Set("gen", d.gen).SetOptional("work", work).Set("result", result).Set("accounting", read)
	if read != "unavailable" {
		e.Set("models", models)
	}
	return d.c.Emit(e)
}

func (d *driver) result(m sdkMessage) error {
	work := d.workOf(m.UserMessageIDs)
	// The native turn ended: none of its own tools runs any more, those it
	// gave no result for among them, which Aqua settles at the idle.
	d.own, d.turning, d.turnWork = map[string]string{}, false, ""
	if err := d.usage(m, work); err != nil {
		return err
	}
	stop := stopEndTurn
	switch {
	case strings.HasPrefix(m.TerminalReason, "aborted_"):
		stop = stopCancelled
	case strings.HasPrefix(m.Subtype, "error_max_"):
		stop = stopLimit
	case m.IsError || d.errored || m.StopReason == "refusal" || m.Subtype != "success":
		stop = stopError
		kind, message := d.failure(m)
		if err := d.c.Emit(brainwire.NewEvent("error").Set("gen", d.gen).SetOptional("work", work).Set("type", kind).Set("message", message)); err != nil {
			return err
		}
	}
	d.errored, d.errKind, d.errWords = false, "", ""
	answered := []string{}
	for _, uuid := range m.UserMessageIDs {
		if p, ok := d.posts[uuid]; ok && !slices.Contains(answered, p.id) && len(answered) < brainwire.MaxList {
			answered = append(answered, p.id)
		}
	}
	return d.c.Emit(brainwire.NewEvent("idle").Set("gen", d.gen).SetOptional("work", work).Set("answered", answered).Set("stop", stop))
}

// failure is the type and the words of a turn that ended in error, by typed
// fields alone: a stop of `refusal` is the model's own; the HTTP status types
// a 429, a 529 and a timeout, which the message's error does not tell apart;
// then the errored message's own error. A rate limit is a plan's used up once
// Claude Code said that limit was reached. Its words are the driver's, then
// the program's for that error.
func (d *driver) failure(m sdkMessage) (string, string) {
	words := d.errWords
	if words == "" {
		words = strings.Join(append([]string{m.Result}, m.Errors...), "\n")
	}
	if m.StopReason == "refusal" {
		return "invalid_request", brainwire.Reason(refusalSentence, []byte(words))
	}
	kind := statusKinds[m.APIErrorStatus]
	if kind == "" {
		kind = d.errKind
	}
	if kind == "" {
		kind = "provider_error"
	}
	said := errorSentence(kind)
	if kind == "rate_limited" && d.limit != nil {
		kind, said = "usage_limited", d.limit.sentence()
	}
	return kind, brainwire.Reason(said, []byte(words))
}

// workOf is the work of the first post a message's uuids name, or none.
func (d *driver) workOf(uuids []string) string {
	for _, uuid := range uuids {
		if p, ok := d.posts[uuid]; ok {
			return p.work
		}
	}
	return ""
}

// ---------------------------------------------------------------------------
// CYFR's tools (toolsock.Handler)

func (d *driver) Tools() []brainwire.Tool { return d.tools }

func (d *driver) Listed() error {
	d.listed = true
	return d.started()
}

func (d *driver) Called(ask, name string, arguments json.RawMessage) (string, error) {
	if !d.running() {
		return "CYFR takes no call now.", nil
	}
	e, refusal := toolsock.Shown(d.gen, d.turnWork, ask, name, arguments)
	if refusal != "" {
		return refusal, nil
	}
	return "", d.c.Emit(e)
}

// ---------------------------------------------------------------------------
// The end

func (d *driver) closeSocket() {
	if d.sock != nil {
		d.sock.Close()
		d.sock = nil
	}
}

// stop ends the session's bridge and all it started, and forgets the session.
func (d *driver) stop() {
	d.closeSocket()
	if d.h != nil {
		d.h.Stop()
	}
	d.h, d.starting, d.due = nil, nil, time.Time{}
	d.server, d.listed, d.listing, d.session = "", false, nil, ""
	d.own, d.posts, d.turning, d.turnWork = map[string]string{}, map[string]post{}, false, ""
}

// Ended is the bridge's own end, which leaves nothing of what it started.
func (d *driver) Ended() error {
	expected, status := d.h.Expected, d.h.Status
	d.stop()
	if expected {
		return nil
	}
	return brainwire.Fail(max(status, 1), brainwire.WhyEnded, "the bridge ended")
}

func (d *driver) Close() {
	close(d.closed)
	if d.aside != nil {
		close(d.aside.stop)
		<-d.aside.ended
	}
	d.stop()
}

// ownName is a tool's name, at most 128 bytes of it.
func ownName(name string) string {
	if len(name) <= 128 {
		return name
	}
	return strings.ToValidUTF8(name[:128], "")
}
