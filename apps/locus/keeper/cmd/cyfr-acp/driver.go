// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"cmp"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// settleOwnServer is the one question the driver answers itself: the
// program's prompt for a call of CYFR's own tool server, the server this
// process named and no other, by the program's own allow-once option for
// that call. CYFR's gate asks the person for such a call as for every call
// of CYFR's tools. False carries that prompt to the person as every other
// (question.go).
const settleOwnServer = true

// defaultStub is CYFR's MCP server in the image.
const defaultStub = "/opt/cyfr/bin/cyfr-stub"

const (
	// answerWait bounds each answer of a start's, and of a one-off
	// program's: a first start may fetch the program.
	answerWait = 150 * time.Second
	// listWait bounds the stub's listing of the tools once the session
	// answered.
	listWait = 30 * time.Second
	// offerWait bounds how long a setting the session does not list is
	// awaited: a program may answer a session before it has read the folder's
	// own models and modes, and tells of them after, as ACP's
	// `config_option_update` (OpenCode, on a slow start).
	offerWait = 10 * time.Second
	// leaveWait bounds leaving a session while the driver stays open.
	leaveWait = 2 * time.Second
	// effortsWait bounds the reading of each model's efforts in a listing,
	// which selects one after another: the models are known by then.
	effortsWait = 3 * time.Second
	// doneWait is how long a prompt whose answer reads as whole is given to go
	// on, where the program answers it only once what the prompt left running
	// has ended (profile.soFar).
	doneWait = time.Second
)

// The stops an idle names.
const (
	stopEndTurn   = "end_turn"
	stopLimit     = "limit"
	stopCancelled = "cancelled"
	stopError     = "error"
)

// A start's stages, one answer awaited at a time, then the tools' listing.
const (
	stageInitialize = "initialize"
	stageNew        = "new"
	stageResume     = "resume"
	stageLoad       = "load"
	stageList       = "list"
	stageConfig     = "config"
	stageOffer      = "offer"
	stageTools      = "tools"
)

// starting is a start not yet answered `started`.
type starting struct {
	resume  bool
	session string
	system  string
	// params are what the session is made or gone on with, beside its id.
	params  map[string]any
	stage   string
	request string
	due     time.Time
	// wanted are the config options the session is to have, in order, and
	// asked those the program was asked to set.
	wanted []configStep
	asked  map[string]bool
	// lacks is the option awaited of a session that does not list it.
	lacks configStep
	// cursors are the pages of the program's sessions read.
	cursors map[string]bool
}

type configStep struct{ category, value, words string }

// prompt is one session/prompt the driver wrote: the name its usage and the
// messages the program names none of go under, the post it carried, and the
// instructions it led with, nil for none. told is the usage already told of one
// that outlives its turn (outlived), its name then another for each turn it is in.
type prompt struct {
	id      int
	name    string
	post    string
	handing map[string]any
	told    json.RawMessage
	turns   int
}

// nativeTurn is a native turn under way: its prompts not yet answered, oldest
// first, and every post its prompts carried, in order. One the program began
// by itself (begun) has neither, unless a post came into it.
type nativeTurn struct {
	open  []*prompt
	posts []string
	// name is what a message of a turn without a prompt goes under.
	name string
	// words says the turn said something since a tool of its last started or
	// ended: the model has gone on, and waits on no tool still open.
	words bool
	// done is when the answer last read as whole, with its usage so far.
	done  time.Time
	usage json.RawMessage
}

// steering is a post written mid-turn as a second prompt, whose answer
// waits on the program's: the earlier prompt's says it took it.
type steering struct {
	post   string
	prompt *prompt
}

type driver struct {
	p              *profile
	harnessCommand []string
	c              *brainwire.Conn
	// socketName is the tool socket's name, stub CYFR's MCP server, and
	// server the name it takes in this start's session (serverName).
	socketName, stub, server string
	// answerWait, listWait, offerWait, effortsWait and doneWait are the
	// driver's bounds (the constants), and modelsWait the wire's of a listing.
	answerWait, listWait, offerWait, effortsWait, doneWait, modelsWait time.Duration

	inbox chan func() error
	// stopApart ends the command that runs beside the loop, nil for none.
	stopApart func() <-chan struct{}
	// tidies are what listings left to be tidied up after their answers.
	tidies []tidied
	sock   *toolsock.Server

	h         *brainwire.Process
	starting  *starting
	config    brainwire.Config
	access    nativeAccess
	tools     []brainwire.Tool
	listed    bool
	session   string
	signedOut bool
	caps      agentCapabilities
	// handing are the instructions as the block the next prompt leads with,
	// nil once one carried them, or where the session took them itself.
	handing map[string]any
	// answer is the session's last session/new, resume or load answer, with
	// its options as last set, and model the model its usage is counted
	// under.
	answer   sessionAnswer
	model    string
	requests int
	prompts  map[string]*prompt
	turn     *nativeTurn
	steer    *steering
	// outlived is the prompt the program has not answered though its turn is
	// over, nil for none: it answers it when what the prompt left running ends,
	// or when the next prompt comes, and either is of the turn then under way.
	outlived *prompt
	// question is the program's request that ended the session, answered as
	// cancelled on the way out; questions are those carried to the person and
	// not yet replied to, by their wire ids, and carried counts those
	// carried in the boot.
	question  *rpc
	questions map[string]*waiting
	carried   uint64
	message   string
	text      strings.Builder
	// broken says a tool call started since the message under way last
	// said anything, in a message the driver named (the program named
	// none): its next text begins a paragraph (chunk).
	broken bool
	// parts maps the id of a message said at a call of CYFR's to the id its
	// words after the call are said under, in the native turn under way
	// (saidBeforeCall).
	parts map[string]string
	own   map[string]*ownCall
	// flushed holds the ids of the session's calls a turn's end ended, each
	// with the count flushedAt had when it was last remembered (own.go's
	// flushedEnd).
	flushed   map[string]uint64
	flushedAt uint64
}

func newDriver(p *profile, command []string, c *brainwire.Conn) *driver {
	c.Env = p.env
	return &driver{p: p, harnessCommand: command, c: c, socketName: toolsock.Name, stub: defaultStub,
		answerWait: answerWait, listWait: listWait, offerWait: offerWait, effortsWait: effortsWait, doneWait: doneWait,
		modelsWait: brainwire.ModelsWait,
		inbox:      make(chan func() error), prompts: map[string]*prompt{}, own: map[string]*ownCall{}}
}

// before says whether the program's version, read before the driver first
// ran it, is older than `floor`. One that named none is not there to run,
// which its start says.
func (d *driver) before(floor [3]int) bool {
	version := d.c.Version()
	return version != "" && !(&brainwire.Probe{Version: version}).AtLeast(floor)
}

func (d *driver) Process() *brainwire.Process { return d.h }

func (d *driver) Inbox() <-chan func() error { return d.inbox }

// Deadline is when the start's awaited answer, or the stub's listing, is
// overdue, and when an answer that reads as whole is taken for whole.
func (d *driver) Deadline() <-chan time.Time {
	switch {
	case d.starting != nil:
		return time.After(time.Until(d.starting.due))
	case d.whole():
		return time.After(time.Until(d.turn.done.Add(d.doneWait)))
	}
	return nil
}

// whole says the turn's answer reads as whole while what runs on keeps its
// prompt open: the model said its words after every tool still open had started,
// the program told the usage so far, and nothing is asked of anyone.
func (d *driver) whole() bool {
	t := d.turn
	return t != nil && !t.done.IsZero() && len(t.open) == 1 && d.steer == nil && (len(d.own) > 0 || d.c.Left()) && !d.asking()
}

// asking says the program waits on the person or on CYFR.
func (d *driver) asking() bool {
	return len(d.questions) > 0 || d.sock != nil && d.sock.Holding()
}

// Expired ends a start the program did not answer in time, that wants a
// setting the program did not come to offer in time, or whose stub did not
// list CYFR's tools in time, and the turn whose answer is whole.
func (d *driver) Expired() error {
	s := d.starting
	if s == nil && d.whole() && !time.Now().Before(d.turn.done.Add(d.doneWait)) {
		return d.outlives()
	}
	if s == nil || time.Now().Before(s.due) {
		return nil
	}
	switch s.stage {
	case stageOffer:
		return d.unoffered(s.lacks)
	case stageTools:
		return brainwire.Fail(1, brainwire.WhyUnanswered, fmt.Sprintf("CYFR's tools did not reach %s: its server for them listed none within %s", d.p.title, d.listWait))
	}
	return brainwire.Fail(1, brainwire.WhyUnanswered, fmt.Sprintf("%s did not answer its start in time (%s)", d.p.title, d.answerWait))
}

func (d *driver) running() bool { return d.h != nil && d.starting == nil && d.session != "" }

// send writes a request of the driver's and answers its key.
func (d *driver) send(method string, params any) (string, error) {
	d.requests++
	return strconv.Itoa(d.requests), d.write(request(d.requests, method, params))
}

// write writes one line to the program, by its start's bound while it starts.
func (d *driver) write(line []byte) error {
	if d.starting == nil {
		return d.h.Write(line)
	}
	inTime, err := d.h.WriteBy(d.starting.due, line)
	if !inTime {
		return d.Expired()
	}
	return err
}

// ---------------------------------------------------------------------------
// Commands

func (d *driver) Command(t string, members map[string]json.RawMessage) error {
	if d.stopApart != nil {
		return brainwire.Fail(2, brainwire.WhyBroken, "a command before the last was answered")
	}
	str := func(name string) string { return brainwire.Str(members, name) }
	switch t {
	case "start":
		return d.start(members, str)
	case "work":
		if !d.running() {
			return d.c.Refuse(str("id"), "No harness runs: a work follows a start.")
		}
		return d.c.Accept(str("id"))
	case "post":
		return d.post(str("id"), str("work"), members)
	case "reply":
		return d.reply(brainwire.ReadReply(members))
	case "answer":
		var isError bool
		_ = json.Unmarshal(members["is_error"], &isError)
		held, written := false, false
		if d.sock != nil {
			held, written = d.sock.Answer(str("ask"), str("content"), isError)
		}
		switch {
		case !held:
			return d.c.Refuse(str("id"), "The harness holds no ask of that id.")
		case !written:
			return d.c.Refuse(str("id"), d.p.title+" no longer waits on that call.")
		}
		return d.c.Accept(str("id"))
	case "models":
		return d.models(str("id"))
	}
	return brainwire.Fail(2, brainwire.WhyBroken, "a command of no kind")
}

// unlistedAccess ends the driver on a start naming an access it does not
// list.
func (d *driver) unlistedAccess() string {
	return "The crew member's access is not one CYFR runs " + d.p.title + " with, so nothing ran."
}

// start holds the start to what the program takes, names CYFR's server
// where it has tools, and then starts the program
// and in it the session (begin). A configuration the program cannot honour
// ends the driver: an access the driver does not list, tools at a version
// that cannot keep them apart from the person's, and a model, effort or mode
// the program refuses.
func (d *driver) start(members map[string]json.RawMessage, str func(string) string) error {
	if d.h != nil {
		return brainwire.Fail(2, brainwire.WhyBroken, "a start while the harness runs")
	}
	d.config, d.tools = brainwire.Config{}, nil
	_ = json.Unmarshal(members["config"], &d.config)
	if raw, ok := members["tools"]; ok {
		_ = json.Unmarshal(raw, &d.tools)
	}
	access, listed := brainwire.Choose(d.p.access, d.config.Access)
	if !listed {
		return brainwire.Fail(2, brainwire.WhyUnfit, d.unlistedAccess())
	}
	d.access = access.Native
	session := str("session")
	s := &starting{resume: session != "", session: session, system: str("system")}
	switch {
	case len(d.tools) == 0:
		return d.begin(s, "")
	case d.before(d.p.binds):
		return brainwire.Fail(1, brainwire.WhyOutdated, fmt.Sprintf("%s %s may hide one MCP server behind another of its name; CYFR's tools need %d.%d.%d or later", d.p.title, d.c.Version(), d.p.binds[0], d.p.binds[1], d.p.binds[2]))
	}
	return d.begin(s, serverName(session))
}

// serverName is the name CYFR's server takes in `session`, or in one that has
// no id yet where it is empty: letters and digits alone, which every program
// spells as they are. It is made of the session's own id, and so cannot be
// read in this source, where a folder the person opens could carry a server
// named after it; and each process that goes on with the session tells the
// model the same words, which the provider's cache then holds. It is no
// secret from what ran in the space before: whoever can place a server under
// a name learned from an earlier run has had their program run as the person
// already, since Antigravity (1.5.26, 1.6.1) and OpenCode (2.4.1, 2.6.6) each
// begin a folder's server without asking.
func serverName(session string) string {
	if session == "" {
		session = brainwire.NewUUID()
	}
	sum := sha256.Sum256([]byte(session))
	return "cyfr" + hex.EncodeToString(sum[:6])
}

// begin starts the program, with the tool socket bound under the server
// name `server` where it is to have CYFR's tools, and asks it to
// initialize.
func (d *driver) begin(s *starting, server string) error {
	cwd, err := os.Getwd()
	if err != nil {
		return brainwire.Fail(1, brainwire.WhyUnrunnable, "the driver has no working folder: "+err.Error())
	}
	servers := []any{}
	if server != "" {
		sock, err := toolsock.Serve(d.socketName, d.inbox, d)
		if err != nil {
			return brainwire.Fail(1, brainwire.WhyUnrunnable, "CYFR's tool socket could not be bound: "+err.Error())
		}
		d.sock = sock
		servers = append(servers, map[string]any{"name": server, "command": d.stub, "args": []string{"--socket", d.socketName}, "env": []any{}})
	}
	h, err := d.c.Spawn(append(append([]string{}, d.harnessCommand...), d.p.args...))
	if err != nil {
		// Spawn has said why on the driver's standard error.
		d.closeSocket()
		return brainwire.Fail(1, brainwire.WhyUnrunnable, "")
	}
	d.h, d.server, d.starting = h, server, s
	s.params = map[string]any{"cwd": cwd, "mcpServers": servers}
	return d.ask(s, stageInitialize, "initialize", initializeParams())
}

// ask writes the start's next request and waits on its answer.
func (d *driver) ask(s *starting, stage, method string, params any) error {
	s.stage, s.due = stage, time.Now().Add(d.answerWait)
	key, err := d.send(method, params)
	s.request = key
	return err
}

// askSession makes the session or goes on with the one named.
func (d *driver) askSession(s *starting, stage string) error {
	params := maps.Clone(s.params)
	if s.resume {
		params["sessionId"] = s.session
	}
	return d.ask(s, stage, "session/"+stage, params)
}

// instruct hands the session its instructions by the strongest documented
// way the program has: ACP's `systemPrompt` where it advertises it; else as a
// new session's rules, where it documents them; else at the head of the first
// prompt, as a text block whose audience is the assistant, which every ACP
// program takes whole.
func (d *driver) instruct(s *starting) {
	switch {
	case s.system == "":
	case offered(d.caps.Session.SystemPrompt):
		s.params["systemPrompt"] = map[string]any{"mode": "append", "content": []any{textBlock(s.system)}}
	case d.p.rules && !s.resume:
		s.params["_meta"] = map[string]any{"rules": s.system}
	default:
		d.handing = textBlock("Your current instructions, in place of any given earlier in this session:\n" + s.system)
		d.handing["annotations"] = map[string]any{"audience": []string{"assistant"}}
	}
}

// post writes the post as a prompt, or, while a prompt runs, as the second
// that steers it where the program takes one. A turn the program began by itself
// takes it as its prompt.
func (d *driver) post(id, work string, members map[string]json.RawMessage) error {
	if !d.running() {
		return d.c.Refuse(id, "No harness runs: a post follows a start.")
	}
	if d.signedOut {
		return d.c.RefuseSignedOut(id, d.p.signedOutSentence)
	}
	if work != d.c.Work() {
		return d.c.Refuse(id, "That post is of another work than the one the harness was given.")
	}
	var content, context []brainwire.Block
	_ = json.Unmarshal(members["content"], &content)
	if raw, ok := members["context"]; ok {
		_ = json.Unmarshal(raw, &context)
	}
	blocks := append(context, content...)
	steers := d.turn != nil && len(d.turn.open) > 0
	// A held ask's answer, or a question's reply, comes after the post's
	// (main.go).
	if d.turn != nil && (steers && !d.p.steers || d.asking()) {
		return d.c.Later(id)
	}
	if steers {
		p, err := d.writePrompt(id, blocks)
		if err != nil {
			return err
		}
		d.steer = &steering{post: id, prompt: p}
		return nil
	}
	d.begun()
	if _, err := d.writePrompt(id, blocks); err != nil {
		return err
	}
	return d.c.Accept(id)
}

// begun is the native turn under way, or one that begins now. The prompt that
// outlived its turn is the new one's.
func (d *driver) begun() *nativeTurn {
	if d.turn == nil {
		d.turn = &nativeTurn{}
		if d.outlived != nil {
			d.turn.open = []*prompt{d.outlived}
			d.outlived = nil
		}
	}
	return d.turn
}

// writePrompt writes the post as a prompt of the turn under way, led by the
// instructions still to be handed, with the post's uuid in its `_meta`.
func (d *driver) writePrompt(id string, blocks []brainwire.Block) (*prompt, error) {
	content := []any{}
	if d.handing != nil {
		content = append(content, d.handing)
	}
	content = append(content, promptContent(blocks, d.caps, d.p.title)...)
	key, err := d.send("session/prompt", map[string]any{"sessionId": d.session, "prompt": content,
		"_meta": map[string]any{"cyfr": map[string]any{"post": brainwire.PostUUID(id)}}})
	if err != nil {
		return nil, err
	}
	p := &prompt{id: d.requests, name: fmt.Sprintf("%s-%d", d.c.Boot, d.requests), post: id, handing: d.handing}
	d.handing = nil
	d.prompts[key] = p
	d.turn.open = append(d.turn.open, p)
	d.turn.posts = append(d.turn.posts, id)
	return p, nil
}

// ---------------------------------------------------------------------------
// The program's lines

func (d *driver) Line(line []byte) error {
	if line == nil {
		return brainwire.Fail(1, brainwire.WhyUnreadable, "a line of the harness's past its bound")
	}
	var m rpc
	if json.Unmarshal(line, &m) != nil {
		return nil
	}
	switch {
	case m.Method == "" && len(m.ID) > 0:
		return d.response(idKey(m.ID), m)
	case asksPerson(m.Method) && len(m.ID) > 0:
		return d.carry(m)
	case m.Method == "$/cancel_request":
		return d.withdrawn(m.Params)
	case m.Method != "" && len(m.ID) > 0:
		return d.write(refuseLine(m.ID, m.Method))
	case m.Method == "session/update":
		return d.update(m.Params)
	}
	return nil
}

// Begins is a question to the person, and what the session says or has a tool
// do past what its turns left open.
func (d *driver) Begins(line []byte) bool {
	var m rpc
	if json.Unmarshal(line, &m) != nil {
		return false
	}
	if m.Method != "session/update" {
		return asksPerson(m.Method) && len(m.ID) > 0
	}
	u, ok := d.read(m.Params)
	return ok && d.begins(u)
}

func (d *driver) begins(u update) bool {
	switch u.Update {
	case "agent_message_chunk":
		return chunkText(u.Content) != ""
	case "tool_call", "tool_call_update":
		_, late := d.flushed[u.ID]
		return u.ID != "" && !late
	}
	return false
}

// Quiet says a turn without a prompt has said its words and runs no tool they
// wait on: ACP has no end for one.
func (d *driver) Quiet() bool {
	t := d.turn
	return d.running() && !d.asking() && (t == nil || len(t.open) == 0 && (len(d.own) == 0 || t.words))
}

func (d *driver) Over() error { return d.over(d.begun(), stopEndTurn, "", "") }

// asks ends the session at a question to the person the wire cannot carry,
// which the driver decides for no one: what the turn said and ran is shown, and
// the turn is cancelled on the way out (Close).
func (d *driver) asks(m rpc) error {
	d.question = &m
	if d.turn != nil {
		if _, err := d.flushOwn(); err != nil {
			return err
		}
		if err := d.said(); err != nil {
			return err
		}
	}
	return brainwire.Fail(1, brainwire.WhyAsked, d.p.title+" asked the person "+m.Method)
}

func (d *driver) response(key string, m rpc) error {
	if s := d.starting; s != nil && key == s.request {
		return d.startStep(s, m)
	}
	if p, ok := d.prompts[key]; ok {
		delete(d.prompts, key)
		return d.answered(p, m)
	}
	return nil
}

// startStep is the start, one answer at a time: initialize; the session
// made, or resumed, else loaded, else looked for in the program's listing;
// its config options set; then the tools' listing.
func (d *driver) startStep(s *starting, m rpc) error {
	switch s.stage {
	case stageInitialize:
		var init initialized
		if m.Error != nil {
			return brainwire.Fail(1, brainwire.WhyRefused, d.p.title+" refused to start its ACP server")
		}
		if json.Unmarshal(m.Result, &init) != nil {
			return brainwire.Fail(1, brainwire.WhyUnreadable, d.p.title+" answered its initialize in a way the driver cannot read")
		}
		d.caps = agentCapabilities{}
		_ = json.Unmarshal(init.Capabilities, &d.caps)
		if code, why := qualify(d.p, init, d.caps); why != "" {
			return brainwire.Fail(1, code, why)
		}
		d.instruct(s)
		switch {
		case !s.resume:
			return d.askSession(s, stageNew)
		case offered(d.caps.Session.Resume):
			return d.askSession(s, stageResume)
		}
		return d.askSession(s, stageLoad)
	case stageNew, stageResume, stageLoad:
		if m.Error != nil {
			return d.notGiven(s, m.Error)
		}
		var answer sessionAnswer
		_ = json.Unmarshal(m.Result, &answer)
		switch {
		case !s.resume && !brainwire.IsID(answer.SessionID):
			return brainwire.Fail(1, brainwire.WhyUnreadable, d.p.title+" started no session the driver can name")
		case s.resume && answer.SessionID != "" && answer.SessionID != s.session:
			return brainwire.Fail(1, brainwire.WhyUnreadable, d.p.title+" went on with another session than the one named")
		}
		d.session = s.session
		if !s.resume {
			d.session = answer.SessionID
		}
		d.taken(answer)
		s.asked = map[string]bool{}
		for _, step := range []configStep{{"model", d.config.Model, "model"}, {"thought_level", d.config.Effort, "effort"}, {"mode", d.access.mode, "access"}} {
			if step.value != "" {
				s.wanted = append(s.wanted, step)
			}
		}
		return d.configure(s)
	case stageList:
		return d.lookedFor(s, m)
	case stageConfig:
		if m.Error != nil {
			return brainwire.Fail(1, brainwire.WhyUnfit, d.p.title+" refused a setting it offers")
		}
		// Its answer is every option as it now stands; one without them
		// shows nothing was set.
		var answer sessionAnswer
		if json.Unmarshal(m.Result, &answer) == nil && answer.Options != nil {
			d.taken(answer)
		}
		return d.configure(s)
	}
	return nil
}

// word is what the program's refusal to go on with a session says of it.
type word int

const (
	// unsaid is a refusal that says nothing of it by its types: the program's
	// whole listing does.
	unsaid word = iota
	lacksIt
	somethingElse
)

// says reads what a refusal to go on with `session` says of it: that the program lacks it, by ACP's typed word naming
// this very one; something else, by that word of another or the program's own
// typed one (profile.saysElse), after which no listing says it is gone; or
// nothing.
func (p *profile) says(e *rpcError, session string) word {
	missing, named := e.notFound()
	switch {
	case missing && named == session:
		return lacksIt
	case missing && named != "", p.saysElse != nil && p.saysElse(e):
		return somethingElse
	}
	return unsaid
}

// notGiven is a session the program did not give. Of one to go on with, its
// typed word that it lacks it is `gone`, and of anything else is uncertain;
// a resume it refused with neither is tried as a load, and after that its
// whole listing is read (says).
func (d *driver) notGiven(s *starting, e *rpcError) error {
	said := d.p.says(e, s.session)
	switch {
	case e.Code == codeSignIn:
		return d.startedSignedOut(s)
	case !s.resume:
		return brainwire.Fail(1, brainwire.WhyRefused, d.p.title+" refused to start the session")
	case said == lacksIt:
		return d.gone()
	case said == somethingElse:
		return d.uncertain()
	case s.stage == stageResume && d.caps.LoadSession:
		return d.askSession(s, stageLoad)
	case offered(d.caps.Session.List):
		s.cursors = map[string]bool{}
		return d.ask(s, stageList, "session/list", listParams(""))
	}
	return d.uncertain()
}

// lookedFor reads one page of every session the program has: a listing read
// to its end that lacks the session says it is gone. The session listed, in
// this folder or another, or a listing that does not read, leaves it be.
func (d *driver) lookedFor(s *starting, m rpc) error {
	if m.Error != nil {
		return d.uncertain()
	}
	here, next, err := readPage(m.Result, s.session)
	switch {
	case err != nil || here || s.cursors[next]:
		return d.uncertain()
	case next == "":
		return d.gone()
	}
	s.cursors[next] = true
	return d.ask(s, stageList, "session/list", listParams(next))
}

func (d *driver) gone() error {
	d.starting = nil
	d.close(d.c.CloseDeadline())
	return d.c.Emit(brainwire.NewEvent("gone"))
}

func (d *driver) uncertain() error {
	return brainwire.Fail(1, brainwire.WhyUncertain, d.p.title+" did not go on with the session and did not say it is gone")
}

// taken keeps a session's answer and the model it counts under.
func (d *driver) taken(answer sessionAnswer) {
	d.answer = answer
	d.model = current(answer.Options, "model")
}

// configure asks for the first of the wanted options the session does not
// have as it stands, so that one a later setting undid is seen, and goes on
// only once the program's own settings show every one. Each is asked for
// once, and only where its option lists it: one the program does not list
// within offerWait and a setting it did not make each end the start, which
// then waits for the tools' listing.
func (d *driver) configure(s *starting) error {
	for _, step := range s.wanted {
		o := option(d.answer.Options, step.category)
		switch {
		case o != nil && o.Current == step.value:
			continue
		case o == nil || !o.offers(step.value):
			if s.stage != stageOffer {
				s.due = time.Now().Add(d.offerWait)
			}
			s.stage, s.request, s.lacks = stageOffer, "", step
			return nil
		case s.asked[step.category]:
			return brainwire.Fail(2, brainwire.WhyUnfit, fmt.Sprintf("%s did not take the crew member's %s, so nothing ran.", d.p.title, step.words))
		}
		s.asked[step.category] = true
		return d.ask(s, stageConfig, "session/set_config_option", optionParams(d.session, o.ID, step.value))
	}
	s.stage, s.request, s.due = stageTools, "", time.Now().Add(d.listWait)
	if d.listed || d.server == "" {
		return d.started(s)
	}
	return nil
}

func (d *driver) unoffered(step configStep) error {
	return brainwire.Fail(2, brainwire.WhyUnfit, fmt.Sprintf("%s does not offer the crew member's %s, so nothing ran.", d.p.title, step.words))
}

// started answers the start once the session answered and the stub listed
// CYFR's tools, which says nothing of the account. A load's replay is never
// passed on, so `held` names none.
func (d *driver) started(s *starting) error {
	d.starting = nil
	return d.c.Emit(brainwire.NewEvent("started").Set("session", d.session).Set("fresh", !s.resume).Set("held", []string{}).
		SetOptional("version", d.c.Version()))
}

// startedSignedOut answers a start the program refused for want of a
// sign-in: the process stays, and every post is refused as signed out
// until the next start.
func (d *driver) startedSignedOut(s *starting) error {
	d.starting = nil
	d.signedOut = true
	d.session = s.session
	if !s.resume {
		d.session = brainwire.NewUUID()
	}
	return d.c.Emit(brainwire.NewEvent("started").Set("session", d.session).Set("fresh", !s.resume).Set("held", []string{}).
		Set("account", brainwire.SignedOut).SetOptional("version", d.c.Version()))
}

// update is what the driver reads of one session/update.
type update struct {
	toolCall
	Update  string                     `json:"sessionUpdate"`
	Message string                     `json:"messageId"`
	Meta    map[string]json.RawMessage `json:"_meta"`
}

// updated is a session/update of the session's own, as written, and the
// notification's own `_meta`.
func (d *driver) updated(params json.RawMessage) (update json.RawMessage, meta map[string]json.RawMessage) {
	var n struct {
		SessionID string                     `json:"sessionId"`
		Update    json.RawMessage            `json:"update"`
		Meta      map[string]json.RawMessage `json:"_meta"`
	}
	if json.Unmarshal(params, &n) != nil || d.session == "" || n.SessionID != d.session {
		return nil, nil
	}
	return n.Update, n.Meta
}

// read reads an update of the running session's own. A sub-agent's frames are
// none (a program that passes them on marks each one, profile's childMeta, or
// each of its turn's, turnMeta): the tool call that started it is the turn's one
// row of it, and its result reaches the person in the member's own words.
func (d *driver) read(params json.RawMessage) (u update, ok bool) {
	raw, meta := d.updated(params)
	ok = raw != nil && d.running() && json.Unmarshal(raw, &u) == nil && (d.p.childMeta == "" || u.Meta[d.p.childMeta] == nil) &&
		(d.p.turnMeta == "" || meta[d.p.turnMeta] != nil)
	return u, ok
}

// update is one session/update of the running session's: every update before
// it runs, a load's replay among them, is dropped, as is each kind the driver
// does not use, but for the session's options, which are read whenever they
// change.
func (d *driver) update(params json.RawMessage) error {
	changed, _ := d.updated(params)
	if options := changedOptions(changed); options != nil {
		d.taken(sessionAnswer{Options: options})
		if s := d.starting; s != nil && s.stage == stageOffer {
			return d.configure(s)
		}
	}
	u, ok := d.read(params)
	if !ok {
		return nil
	}
	if u.over() {
		// One a turn left running runs no more.
		if err := d.c.Behind(u.ID); err != nil {
			return err
		}
	}
	if d.turn == nil && d.begins(u) {
		d.begun()
	}
	t := d.turn
	if t == nil {
		d.late(u.toolCall)
		return nil
	}
	switch u.Update {
	case "agent_thought_chunk":
		t.done = time.Time{}
	case "agent_message_chunk":
		if text := chunkText(u.Content); text != "" {
			t.words, t.done = true, time.Time{}
			return d.chunk(d.messageID(u.Message), text)
		}
	case "usage_update":
		if d.p.soFar == nil || !t.words {
			return nil
		}
		if usage := d.p.soFar(u.Meta); usage != nil {
			t.usage, t.done = usage, time.Now()
		}
	case "tool_call", "tool_call_update":
		if d.late(u.toolCall) {
			return nil
		}
		// A word of how one still open gets on changes nothing of the answer.
		if u.Update == "tool_call" || u.over() {
			t.words, t.done = false, time.Time{}
		}
		// A program that names no message gives no end to one: the words
		// it says after a tool call of its own starts stay in the message
		// under way, a paragraph of their own (a call of CYFR's ends the
		// message, saidBeforeCall). An update of a call already started
		// breaks nothing.
		if _, started := d.own[u.ID]; !started && u.ID != "" && d.ownMessage(d.message) {
			d.broken = true
		}
		return d.ownUpdate(u.toolCall)
	}
	return nil
}

// chunkText is the text of a message chunk's one block, or "" for one that
// is no text.
func chunkText(content json.RawMessage) string {
	var block struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(content, &block) != nil || block.Type != "text" {
		return ""
	}
	return block.Text
}

// messageID is the id a message chunk is said under: the program's where
// it gives one, else the message under way's, else the turn's prompt's, else
// the turn's own.
func (d *driver) messageID(given string) string {
	if brainwire.IsID(given) {
		return given
	}
	id := d.message
	if id == "" && len(d.turn.open) > 0 {
		id = d.turn.open[len(d.turn.open)-1].name
	}
	if id == "" {
		d.turn.name = cmp.Or(d.turn.name, d.c.Boot+"-"+brainwire.NewUUID())
		id = d.turn.name
	}
	return id
}

// ownMessage says the message id is one the driver named (messageID).
func (d *driver) ownMessage(id string) bool {
	return strings.HasPrefix(id, d.c.Boot+"-")
}

// chunk is one message chunk's text, said under the message id, or under
// the id its words after a call of CYFR's take (saidBeforeCall): a new id
// says the message under way whole first. Text after a tool call that
// broke the message begins with the line feeds that make one blank line
// between it and what came before, in the delta itself, so what streams
// is what is said.
func (d *driver) chunk(id, text string) error {
	for {
		next, ok := d.parts[id]
		if !ok {
			break
		}
		id = next
	}
	if d.message != "" && id != d.message {
		if err := d.said(); err != nil {
			return err
		}
	}
	if d.broken && id == d.message {
		before := d.text.String()
		feeds := len(before) - len(strings.TrimRight(before, "\n")) + len(text) - len(strings.TrimLeft(text, "\n"))
		if feeds < 2 {
			text = strings.Repeat("\n", 2-feeds) + text
		}
	}
	d.broken = false
	d.message = id
	d.text.WriteString(text)
	return d.c.Stream(brainwire.NewEvent("text").Set("message", id), text)
}

// said says the message under way whole. A message whose whole text is
// blank is said of nothing, so no empty line of the turn's is stored: what
// streamed of it lands no row, and the holder withdraws it at the native
// turn's end (Aqua.Harness.Program).
func (d *driver) said() error {
	if d.message == "" {
		return nil
	}
	id, text := d.message, d.text.String()
	d.message = ""
	d.text.Reset()
	d.broken = false
	if strings.TrimSpace(text) == "" {
		return nil
	}
	return d.c.EmitText(brainwire.NewEvent("said").Set("message", id), "text", text)
}

// saidBeforeCall says the message under way whole before a call of CYFR's
// is asked, since what the call does is stored at once: the words said
// before the call are stored before it. The message's words after the call
// are a message of their own, said under a new id, of the driver's naming
// where the program named none, since a message's row settles what
// streamed under its id (Aqua.Loop.Stream). Words that are only blank are
// said of nothing: they stay with the message under way.
func (d *driver) saidBeforeCall() error {
	id := d.message
	if id == "" || strings.TrimSpace(d.text.String()) == "" {
		return nil
	}
	if err := d.said(); err != nil {
		return err
	}
	next := brainwire.NewUUID()
	if d.ownMessage(id) {
		next = d.c.Boot + "-" + next
	}
	if d.parts == nil {
		d.parts = map[string]string{}
	}
	d.parts[id] = next
	return nil
}

// answered is a prompt's answer. A steer waits on it: the earlier prompt's
// answer once the later was written says the program took the later into
// the turn, and the later's own error says it did not, unless the error is
// one that leaves that open. A prompt answered while a later one of its turn
// is open was steered into, and the turn goes on; the last one's answer ends
// the native turn. Instructions that led a prompt answered with an error are
// handed again.
func (d *driver) answered(p *prompt, m rpc) error {
	if p.handing != nil && m.Error != nil {
		d.handing = p.handing
	}
	if d.outlived == p {
		d.outlived = nil
	}
	t := d.turn
	if t == nil {
		return nil
	}
	for i, open := range t.open {
		if open == p {
			t.open = append(t.open[:i:i], t.open[i+1:]...)
			break
		}
	}
	if st := d.steer; st != nil {
		d.steer = nil
		if st.prompt != p || m.Error == nil {
			if err := d.c.Accept(st.post); err != nil {
				return err
			}
			return d.ended(t, p, m)
		}
		for i, id := range t.posts {
			if id == st.post {
				t.posts = append(t.posts[:i:i], t.posts[i+1:]...)
				break
			}
		}
		words := d.p.title + " did not take the message sent during its turn."
		var err error
		switch m.Error.Code {
		case codeInvalidRequest, codeNoMethod, codeInvalidParams:
			err = d.c.Refuse(st.post, words)
		default:
			err = d.c.RefuseAs(st.post, brainwire.Uncertain, d.p.title+" answered the message sent during its turn with an error, so it may have taken it.")
		}
		if err != nil {
			return err
		}
	}
	return d.ended(t, p, m)
}

type promptResult struct {
	StopReason string                     `json:"stopReason"`
	Usage      json.RawMessage            `json:"usage"`
	Meta       map[string]json.RawMessage `json:"_meta"`
}

// ended passes a prompt's answer on: its usage, where it carries any, and,
// for the turn's last open prompt, its message said whole, its error and
// its `idle` naming every post the turn's prompts carried.
func (d *driver) ended(t *nativeTurn, p *prompt, m rpc) error {
	var result promptResult
	if m.Error == nil {
		_ = json.Unmarshal(m.Result, &result)
		if d.p.usage != nil {
			result.Usage = d.p.usage(result.Meta)
		}
	}
	last := len(t.open) == 0
	if len(result.Usage) > 0 || (last && m.Error == nil) {
		if err := d.count(p, result.Usage); err != nil {
			return err
		}
	}
	if !last {
		return nil
	}
	stop, kind, words := stopEndTurn, "", ""
	switch {
	case m.Error != nil:
		now := time.Now()
		kind, _ = failed(d.p, m.Error, now)
		words = brainwire.Reason(errorSentence(d.p, m.Error, now), []byte(m.Error.Message))
	case result.StopReason == "end_turn":
	case result.StopReason == "cancelled":
		stop = stopCancelled
	case result.StopReason == "max_tokens" || result.StopReason == "max_turn_requests":
		stop = stopLimit
	case result.StopReason == "refusal":
		kind = "invalid_request"
		words = brainwire.Reason(kindSentence(d.p, kind, 0), nil)
	default:
		kind = "provider_error"
		words = strayStopSentence(d.p)
	}
	if kind != "" {
		stop = stopError
	}
	return d.over(t, stop, kind, words)
}

// count passes on the usage of a prompt so far, less what was told of it.
func (d *driver) count(p *prompt, so json.RawMessage) error {
	usage := brainwire.NewEvent("usage").Set("result", p.name)
	accounting, models := promptUsage(less(so, p.told), d.model, d.p)
	usage.Set("accounting", accounting)
	if accounting != "unavailable" {
		usage.Set("models", models)
	}
	return d.c.Emit(usage)
}

// outlives ends the turn whose answer is whole, and keeps its prompt.
func (d *driver) outlives() error {
	t := d.turn
	p := t.open[0]
	if err := d.count(p, t.usage); err != nil {
		return err
	}
	p.told = t.usage
	p.turns++
	p.name = fmt.Sprintf("%s-%d-%d", d.c.Boot, p.id, p.turns)
	d.outlived = p
	return d.over(t, stopEndTurn, "", "")
}

// over ends the native turn `t`: its message said whole, its questions let go
// of, its error, of `kind`, and its `idle` naming every post its prompts
// carried.
func (d *driver) over(t *nativeTurn, stop, kind, words string) error {
	left, err := d.flushOwn()
	if err != nil {
		return err
	}
	if stop == stopEndTurn {
		for _, call := range left {
			if call.runs == "" || !call.running {
				continue
			}
			if err := d.c.Behind(call.id, brainwire.Left{Words: call.words()}); err != nil {
				return err
			}
		}
	}
	if err := d.said(); err != nil {
		return err
	}
	if err := d.unaskAll(); err != nil {
		return err
	}
	if kind != "" {
		if err := d.c.Emit(brainwire.NewEvent("error").Set("type", kind).Set("message", words)); err != nil {
			return err
		}
	}
	posts := t.posts
	if posts == nil {
		posts = []string{}
	}
	d.turn = nil
	d.parts = nil
	return d.c.Emit(brainwire.NewEvent("idle").Set("answered", posts).Set("stop", stop))
}

// Ended is the program's own end: its process group is ended before the
// driver lets go of it, so no process it started outlives the driver.
func (d *driver) Ended() error {
	status := d.h.Status
	d.h.Stop()
	d.h = nil
	if status == 0 {
		status = 1
	}
	return brainwire.Fail(status, brainwire.WhyEnded, "the harness ended")
}

// Close ends the command beside the loop, then closes the program, if one
// runs: the session is the program's to keep, and the next start goes on
// with it. The session is left in ACP's own way (leave), then the program's
// input closes, and Stop asks it to end and kills it at the bound. The tool
// socket closes after the program has ended.
func (d *driver) Close() {
	deadline := d.c.BeginClose()
	for _, t := range d.tidies {
		close(t.stop)
	}
	d.close(deadline)
	for _, t := range d.tidies {
		select {
		case <-t.done:
		case <-d.c.CloseDue():
		}
	}
	d.tidies = nil
}

func (d *driver) close(deadline time.Time) {
	var ended <-chan struct{}
	if d.stopApart != nil {
		ended = d.stopApart()
		d.stopApart = nil
	}
	if d.turn != nil {
		// Shown before the program is stopped, whatever it writes after.
		_, _ = d.flushOwn()
	}
	if d.h != nil {
		d.leave(deadline)
		d.h.Stop()
		d.h = nil
	}
	if ended != nil {
		select {
		case <-ended:
		case <-d.c.CloseDue():
		}
	}
	d.closeSocket()
	d.server = ""
	d.starting = nil
	d.session = ""
	d.signedOut = false
	d.listed = false
	d.handing = nil
	d.answer = sessionAnswer{}
	d.model = ""
	d.prompts = map[string]*prompt{}
	d.turn = nil
	d.outlived = nil
	d.steer = nil
	d.question = nil
	d.questions = nil
	d.message = ""
	d.text.Reset()
	d.broken = false
	d.parts = nil
	d.own = map[string]*ownCall{}
	d.flushed, d.flushedAt = nil, 0
}

// leave ends the native turn under way and lets go of the session: the turn
// is cancelled, with the questions it asked, and its prompts' answers
// awaited, then the session is closed where the program closes one, within
// the time remaining. One writer writes every line in its order, however
// many, so no question's answer is overtaken by the close, nor lost to the
// program's end: a program that reads nothing holds the writer, never the
// bounds.
func (d *driver) leave(deadline time.Time) {
	if d.session == "" || d.signedOut {
		return
	}
	if deadline.IsZero() {
		deadline = time.Now().Add(leaveWait)
	}
	wait, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	lines, written := &outbox{ready: make(chan struct{}, 1)}, make(chan struct{})
	go lines.write(d.h, written)
	defer func() {
		lines.close()
		select {
		case <-written:
		case <-wait.Done():
		}
	}()
	if len(d.prompts) > 0 {
		lines.put(notification("session/cancel", map[string]any{"sessionId": d.session}))
		if d.question != nil {
			lines.put(cancelledLine(*d.question))
		}
		// ACP's answer to each question of a cancelled turn, in the order
		// they were asked; nothing of one is replayed.
		held := slices.SortedFunc(maps.Values(d.questions), func(a, b *waiting) int { return cmp.Compare(a.seq, b.seq) })
		for _, q := range held {
			lines.put(cancelledLine(rpc{ID: q.id, Method: q.method}))
		}
		d.questions = nil
		if !d.awaited(wait.Done(), lines, func(key string) bool {
			delete(d.prompts, key)
			return len(d.prompts) == 0
		}) {
			return
		}
	}
	if offered(d.caps.Session.Close) {
		d.requests++
		last := strconv.Itoa(d.requests)
		lines.put(request(d.requests, "session/close", map[string]any{"sessionId": d.session}))
		d.awaited(wait.Done(), lines, func(key string) bool { return key == last })
	}
}

// awaited reads what the program writes until `done` takes an answer of its
// as the last awaited, and says so; it says no once the program ends or
// the close's deadline passes. A question it asks meanwhile is cancelled
// with the turn.
func (d *driver) awaited(over <-chan struct{}, lines *outbox, done func(key string) bool) bool {
	for {
		select {
		case line := <-d.h.Lines:
			var m rpc
			if json.Unmarshal(line, &m) != nil {
				continue
			}
			switch {
			case m.Method == "" && len(m.ID) > 0 && done(idKey(m.ID)):
				return true
			case asksPerson(m.Method) && len(m.ID) > 0:
				lines.put(cancelledLine(m))
			}
		case <-d.h.Done:
			return false
		case <-over:
			return false
		}
	}
}

// outbox is the lines of a session's leaving, in order, for its one writer:
// it takes every line put, however many, and never holds the one who puts.
type outbox struct {
	mu     sync.Mutex
	lines  [][]byte
	closed bool
	ready  chan struct{}
}

func (o *outbox) put(line []byte) {
	o.mu.Lock()
	o.lines = append(o.lines, line)
	o.mu.Unlock()
	o.wake()
}

// close says nothing more is put; the writer ends once it has written the
// rest.
func (o *outbox) close() {
	o.mu.Lock()
	o.closed = true
	o.mu.Unlock()
	o.wake()
}

func (o *outbox) wake() {
	select {
	case o.ready <- struct{}{}:
	default:
	}
}

// write writes each line to the program as it is put, and closes `written`
// once the outbox is closed and empty.
func (o *outbox) write(h *brainwire.Process, written chan<- struct{}) {
	defer close(written)
	for range o.ready {
		for {
			o.mu.Lock()
			lines, closed := o.lines, o.closed
			o.lines = nil
			o.mu.Unlock()
			for _, line := range lines {
				h.WriteUnchecked(line)
			}
			if len(lines) == 0 {
				if closed {
					return
				}
				break
			}
		}
	}
}
