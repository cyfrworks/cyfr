// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

const driverName = "cyfr-codex"

// cyfrsToolsAllowed has Codex allow every call of CYFR's own tool server by
// its own documented setting for that server alone
// (`default_tools_approval_mode = "approve"`, toolServer), so Codex never
// asks before one: CYFR's gate asks the person for such a call itself. It
// is the one thing the driver settles for the person; false leaves Codex
// to ask as it asks for any server's tool.
const cyfrsToolsAllowed = true

// The stops an idle names.
const (
	stopEndTurn   = "end_turn"
	stopCancelled = "cancelled"
	stopError     = "error"
)

type post struct{ id, work string }

// turn is a native turn under way: the work of the first post it holds and
// the posts it holds, as Codex names them by their uuids.
type turn struct {
	work     string
	answered []string
	seen     map[string]bool
}

// waiting is the delivery the holder waits on Codex's answer for: the
// command's id, what was asked, and the request answering it.
type waiting struct {
	id      string
	kind    string
	request string
	work    string
	uuid    string
	input   []any
}

type driver struct {
	harnessCommand []string
	c              *brainwire.Conn
	home           string

	h *brainwire.Process
	// aside is what runs away from the loop with an app-server not yet, or
	// never, the session's (apart), and inbox what it and the tool socket
	// hand the loop.
	aside *aside
	inbox chan func() error

	// The start's tools, the socket Codex reaches them by, the server's name
	// in its configuration, its calls under way by their items, and the
	// calls whose item has not come (tools.go).
	stub, socketName string
	sock             *toolsock.Server
	tools            []brainwire.Tool
	server           string
	calls            []*call
	early            []early

	waiting *waiting
	gen     uint64
	session string
	// admitted is the work begun last, "" for none (work).
	admitted string
	model    string
	config   brainwire.Config
	signedIn bool
	// handing is the instructions the resumed thread is still to be handed
	// before its first post, none when they are unchanged (instructions.go).
	handing  string
	requests int
	// others is set from the first sign of a thread not the session's (a
	// sub-agent's): an event of its own, or the session's call of one.
	// Whether the session's total holds a sub-agent's counts is not
	// established, so from then on its usage is partial.
	others bool
	// reached is when the limits Codex reported reached in the native turn
	// that runs lift, in Unix seconds, or 0 (reachedReset): each turn begins
	// with none.
	reached int64
	// resumed is set while a resumed thread has sent no usable total, one
	// that carries counts: its first is partial, since it may end a stretch
	// a sub-agent worked in whose total's event never committed, and
	// nothing of `others` outlives the process that saw it.
	resumed bool
	// What the native turns name: each post by its uuid, each turn under
	// way, the one Codex runs now, and the harness's own tools running.
	posts  map[string]post
	turns  map[string]*turn
	active string
	own    map[string]string
	// changing is what each file change under way changes, by its item, for
	// its approval's question.
	changing map[string]string
	// The questions Codex waits on its person for, by the wire's id, and how
	// many this boot asked (questions.go).
	questions      map[string]*question
	questionsAsked int
}

func newDriver(command []string, c *brainwire.Conn, home string) brainwire.Driver {
	return &driver{harnessCommand: command, c: c, home: home, inbox: make(chan func() error), stub: defaultStub, socketName: toolsock.Name,
		posts: map[string]post{}, turns: map[string]*turn{}, own: map[string]string{},
		changing: map[string]string{}, questions: map[string]*question{}}
}

func (d *driver) Process() *brainwire.Process { return d.h }

// Deadline is none: each answer waited on is bounded where it is read, away
// from the loop (answerWait), and a turn's by the holder's clock.
func (d *driver) Deadline() <-chan time.Time { return nil }

// Expired is never called, with no deadline.
func (d *driver) Expired() error { return nil }

// Inbox carries the tool socket's requests and what ran apart.
func (d *driver) Inbox() <-chan func() error { return d.inbox }

func (d *driver) running() bool { return d.h != nil && d.session != "" }

// nextID is a request id of the driver's: unique to the process, so no
// answer is taken for another request's.
func (d *driver) nextID(what string) string {
	d.requests++
	return fmt.Sprintf("cyfr-%s-%d", what, d.requests)
}

// ---------------------------------------------------------------------------
// Commands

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
	case "reply":
		return d.reply(brainwire.ReadReply(members))
	case "forget":
		return d.forget(str("id"), str("session"))
	case "rest":
		return nil
	}
	return brainwire.Fail(2, brainwire.WhyBroken, "a command of no kind")
}

// work begins the work `work`, which Codex is told nothing of: the posts and
// the answers after it are its own, until another begins.
func (d *driver) work(id, work string) error {
	if !d.running() {
		return d.c.Refuse(id, "No harness runs: a work follows a start.")
	}
	d.admitted = work
	return d.c.Accept(id)
}

func (d *driver) post(id, work string, members map[string]json.RawMessage) error {
	if !d.running() {
		return d.c.Refuse(id, "No harness runs: a post follows a start.")
	}
	if work != d.admitted {
		return d.c.Refuse(id, anotherWork)
	}
	var content, context []brainwire.Block
	_ = json.Unmarshal(members["content"], &content)
	if raw, ok := members["context"]; ok {
		_ = json.Unmarshal(raw, &context)
	}
	w := &waiting{id: id, kind: "post", work: work, uuid: brainwire.PostUUID(id), input: inputItems(append(context, content...))}
	d.waiting = w
	if !d.signedIn {
		// Codex was signed out when it started: the sign-in is read again,
		// since the person may have signed in on the terminal since.
		w.kind = "post-account"
		w.request = d.nextID("account")
		return d.h.Write(request(w.request, "account/read", map[string]any{}))
	}
	return d.deliver(w)
}

// deliver writes the post, after the changed instructions the thread is
// still to be handed: into the native turn under way (`turn/steer`),
// or as a turn of its own. The post is `accepted` once Codex answers its
// request; one Codex refuses is not written.
func (d *driver) deliver(w *waiting) error {
	if d.handing != "" {
		if !clearHanded(d.home, d.session) {
			d.waiting = nil
			return d.c.Refuse(w.id, unrecordedSentence)
		}
		w.kind = "instructions"
		w.request = d.nextID("instructions")
		return d.h.Write(injectInstructions(w.request, d.session, d.handing))
	}
	d.posts[w.uuid] = post{id: w.id, work: w.work}
	if d.active != "" {
		w.kind = "steer"
		w.request = d.nextID("steer")
		return d.h.Write(turnSteer(w.request, d.session, d.active, w.input, w.uuid))
	}
	w.kind = "turn"
	w.request = d.nextID("turn")
	return d.h.Write(turnStart(w.request, d.session, w.input, w.uuid, d.config))
}

// anotherWork refuses a post and an answer of a work not begun, or of one
// another has followed: nothing of it was written.
const anotherWork = "That is of another work than the one begun."

// answer returns CYFR's answer to the call Codex holds as `ask`, one of a
// turn of the work begun.
func (d *driver) answer(id, ask, content string, isError bool) error {
	for _, c := range d.calls {
		if c.ask == ask && (d.admitted == "" || d.workOf(c.turn) != d.admitted) {
			return d.c.Refuse(id, anotherWork)
		}
	}
	if d.running() && d.sock != nil {
		if held, written := d.sock.Answer(ask, content, isError); held && written {
			return d.c.Accept(id)
		}
	}
	return d.c.Refuse(id, "The harness holds no ask of that id.")
}

// models answers Codex's model listing, every page of it, from an
// app-server of its own. Codex lists them signed in or not, so it says
// nothing of the account (status.go).
func (d *driver) models(id string) error {
	failed := func(err error) error {
		return d.c.Refuse(id, brainwire.Reason("OpenAI Codex did not list its models", []byte(err.Error())))
	}
	return d.once(failed, func(c *client) func() error {
		listing, refused, err := c.pages("model/list", map[string]any{})
		if refused != nil {
			err = errors.New("it refused to list them")
		}
		if err != nil {
			return func() error { return failed(err) }
		}
		return func() error { return d.listed(id, listing) }
	})
}

// listed answers a listing: each model as Codex names it, with the efforts
// that model takes, in the listing's order, and the one Codex marks its
// default.
func (d *driver) listed(id string, listing []json.RawMessage) error {
	models := []brainwire.Model{}
	var byDefault string
	for _, raw := range listing {
		var entry struct {
			ID          string `json:"id"`
			DisplayName string `json:"displayName"`
			IsDefault   bool   `json:"isDefault"`
			Efforts     []struct {
				Effort string `json:"reasoningEffort"`
			} `json:"supportedReasoningEfforts"`
		}
		if json.Unmarshal(raw, &entry) != nil {
			continue
		}
		efforts := make([]string, 0, len(entry.Efforts))
		for _, level := range entry.Efforts {
			efforts = append(efforts, level.Effort)
		}
		models = brainwire.AppendModel(models, entry.ID, entry.DisplayName, efforts)
		if entry.IsDefault && byDefault == "" && brainwire.IsID(entry.ID) {
			byDefault = entry.ID
		}
	}
	return d.c.Emit(brainwire.NewEvent("models").Set("id", id).Set("models", models).Set("access", accessChoices).
		SetOptional("default", byDefault))
}

// ---------------------------------------------------------------------------
// Codex's lines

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
		var id string
		_ = json.Unmarshal(m.ID, &id)
		return d.response(id, m)
	case m.Method != "" && len(m.ID) > 0:
		return d.request(m)
	case m.Method != "":
		return d.notification(m.Method, m.Params)
	}
	return nil
}

// response is Codex's answer to a request of the driver's for the post the
// holder waits on.
func (d *driver) response(id string, m rpc) error {
	w := d.waiting
	if w == nil || id != w.request {
		return nil
	}
	switch w.kind {
	case "post-account":
		said, runs := accountOf(m.Result, m.Error != nil)
		if runs {
			d.signedIn = true
			return d.deliver(w)
		}
		d.waiting = nil
		switch {
		case m.Error != nil:
			return d.c.Refuse(w.id, unreadAccountSentence)
		case said.Standing == brainwire.SignedOut:
			return d.c.RefuseSignedOut(w.id, signedOutSentence)
		}
		return d.c.Refuse(w.id, unknownAccountSentence)
	case "instructions":
		if m.Error != nil {
			d.waiting = nil
			return d.c.Refuse(w.id, instructionsSentence)
		}
		recordHanded(d.home, d.session, d.handing)
		d.handing = ""
		return d.deliver(w)
	case "steer":
		if m.Error == nil {
			d.waiting = nil
			return d.c.Accept(w.id)
		}
		// Codex refuses a request it did not take as invalid (-32600): the
		// turn it named ended meanwhile, or another runs, and the post
		// starts a turn of its own. Any other error leaves whether it took
		// the post unknown, and it is not written again.
		if m.Error.Code != invalidRequest {
			d.waiting = nil
			return d.c.RefuseAs(w.id, brainwire.Uncertain, takenUnknownSentence)
		}
		w.kind = "turn"
		w.request = d.nextID("turn")
		return d.h.Write(turnStart(w.request, d.session, w.input, w.uuid, d.config))
	case "turn":
		d.waiting = nil
		if m.Error != nil && m.Error.Code != invalidRequest {
			return d.c.RefuseAs(w.id, brainwire.Uncertain, takenUnknownSentence)
		}
		if m.Error != nil {
			return d.c.Refuse(w.id, brainwire.Reason("OpenAI Codex did not take the post", []byte(m.Error.Message)))
		}
		var r struct {
			Turn struct {
				ID string `json:"id"`
			} `json:"turn"`
		}
		_ = json.Unmarshal(m.Result, &r)
		if r.Turn.ID != "" && d.active == "" {
			d.active = r.Turn.ID
		}
		return d.c.Accept(w.id)
	}
	return nil
}

// accountTypes are the accounts Codex's own schema answers `account/read`
// with (0.179.0), each with the members it requires beside its type and
// what it is on the wire. A cloud's own credential may be a key or a
// sign-in, which Codex does not say.
var accountTypes = map[string]struct {
	members  []string
	standing string
}{
	"apiKey":        {nil, brainwire.KeySet},
	"chatgpt":       {[]string{"email", "planType"}, brainwire.SignedIn},
	"amazonBedrock": {nil, brainwire.Unknown},
	"gcp":           {nil, brainwire.Unknown},
}

// accountOf is what Codex's answer to `account/read` says. The answer has
// one shape: `requiresOpenaiAuth` a boolean and `account` present, null or
// one of accountTypes, the members spelled exactly so. Anything else, a
// read that failed among it, is not known, so a shape not yet seen never
// reads signed out.
//
// In that shape no account is signed out where one is required, and not
// needed where none is (another provider's configuration). A key is there,
// a dead one's among them. Nothing of the account is kept but that and a
// ChatGPT account's `planType`. `runs` says that a turn may be sent: the
// answer names an account, or that none is needed.
func accountOf(result json.RawMessage, refused bool) (said brainwire.Account, runs bool) {
	unknown := brainwire.Account{Standing: brainwire.Unknown}
	var answer, account map[string]json.RawMessage
	var requires *bool
	if refused || json.Unmarshal(result, &answer) != nil ||
		json.Unmarshal(answer["requiresOpenaiAuth"], &requires) != nil || requires == nil ||
		json.Unmarshal(answer["account"], &account) != nil {
		return unknown, false
	}
	if account == nil {
		if *requires {
			return brainwire.Account{Standing: brainwire.SignedOut}, false
		}
		return brainwire.Account{Standing: brainwire.NotNeeded}, true
	}
	kind, known := accountTypes[brainwire.Str(account, "type")]
	if !known {
		return unknown, false
	}
	for _, member := range kind.members {
		if _, present := account[member]; !present {
			return unknown, false
		}
	}
	return brainwire.Account{Standing: kind.standing, Plan: brainwire.Str(account, "planType")}, true
}

// signedOut is all a start says of the account: SignedOut, or "".
func signedOut(standing string) string {
	if standing == brainwire.SignedOut {
		return standing
	}
	return ""
}

// request is a request of Codex's: one that asks the person something is
// their question (questions.go), and any other is refused.
func (d *driver) request(m rpc) error {
	if err := d.c.Stirs("asked for " + m.Method); err != nil {
		return err
	}
	if asksThePerson(m.Method) {
		return d.asked(m)
	}
	return d.h.Write(refuseLine(m.ID, m.Method))
}

// workOf is the work of the native turn `id`: the work of the first post
// Codex named in it, or none for a turn no post started.
func (d *driver) workOf(id string) string {
	if t, ok := d.turns[id]; ok {
		return t.work
	}
	return ""
}

// turnOf is the native turn `id` under way.
func (d *driver) turnOf(id string) *turn {
	t, ok := d.turns[id]
	if !ok {
		t = &turn{seen: map[string]bool{}}
		d.turns[id] = t
	}
	return t
}

// notification is one of Codex's of the session's own thread: another
// thread's (a sub-agent's) is not the session's, and nothing of it is
// passed on.
func (d *driver) notification(method string, params json.RawMessage) error {
	if !d.running() {
		return nil
	}
	// A turn, its items and what they say, a sub-agent's among them.
	if strings.HasPrefix(method, "turn/") || strings.HasPrefix(method, "item/") {
		if err := d.c.Stirs("sent " + method); err != nil {
			return err
		}
	}
	// The account's limits name no thread.
	if method == "account/rateLimits/updated" {
		d.reached = reachedReset(params)
		return nil
	}
	var n notice
	ok := json.Unmarshal(params, &n) == nil
	if ok && n.ThreadID != "" && n.ThreadID != d.session {
		d.others = true
	}
	// Codex no longer waits on a request it resolved, its own way or as a
	// server withdrew it, nor on one of a turn that ended.
	if method == "serverRequest/resolved" {
		var r struct {
			RequestID json.RawMessage `json:"requestId"`
		}
		if json.Unmarshal(params, &r) == nil && r.RequestID != nil {
			return d.settled(func(q *question) bool { return bytes.Equal(q.request, r.RequestID) })
		}
		return nil
	}
	if ok && method == "turn/completed" {
		d.called(func(c *call) bool { return c.thread == n.ThreadID && c.turn == n.Turn.ID })
		if err := d.settled(func(q *question) bool { return q.thread == n.ThreadID && q.turn == n.Turn.ID }); err != nil {
			return err
		}
	}
	if ok && d.server != "" && n.Item.Type == "mcpToolCall" && n.Item.Server == d.server {
		switch method {
		case "item/started":
			return d.calling(n.ThreadID, n.TurnID, n.Item)
		case "item/completed":
			d.called(func(c *call) bool { return c.thread == n.ThreadID && c.item == n.Item.ID })
		}
		return nil
	}
	if !ok || n.ThreadID != d.session {
		return nil
	}
	work := d.workOf(n.TurnID)
	switch method {
	case "turn/started":
		d.reached = 0
		d.turnOf(n.Turn.ID)
		if d.active == "" {
			d.active = n.Turn.ID
		}
	case "item/started":
		if n.Item.Type == subAgentCall || n.Item.Type == subAgentActivity {
			d.others = true
		}
		switch {
		case n.Item.Type == subAgentActivity && string(n.Item.Kind) != `"started"`:
		case n.Item.Type == "userMessage":
			d.holds(n.TurnID, n.Item.ClientID)
		case ownTools[n.Item.Type]:
			d.own[n.Item.ID] = n.Item.Type
			if n.Item.Type == "fileChange" {
				d.changing[n.Item.ID] = n.Item.started()
			}
			return d.c.Emit(brainwire.NewEvent("own").Set("gen", d.gen).SetOptional("work", work).Set("call", brainwire.CallID(n.Item.ID)).
				Set("name", n.Item.Type).Set("kind", ownKind(n.Item.Type)).Set("phase", "start").SetOptional("detail", n.Item.started()))
		}
	case "item/agentMessage/delta":
		if n.Delta != "" {
			return d.c.Stream(brainwire.NewEvent("text").Set("gen", d.gen).SetOptional("work", work).Set("message", d.messageID(n.ItemID)), n.Delta)
		}
	case "item/completed":
		switch {
		case n.Item.Type == "userMessage":
			d.holds(n.TurnID, n.Item.ClientID)
		case n.Item.Type == "agentMessage" && n.Item.Text != "":
			return d.c.EmitText(brainwire.NewEvent("said").Set("gen", d.gen).SetOptional("work", work).Set("message", d.messageID(n.Item.ID)), "text", n.Item.Text)
		default:
			delete(d.changing, n.Item.ID)
			if name, ok := d.own[n.Item.ID]; ok {
				delete(d.own, n.Item.ID)
				return d.c.Emit(brainwire.NewEvent("own").Set("gen", d.gen).SetOptional("work", work).Set("call", brainwire.CallID(n.Item.ID)).
					Set("name", name).Set("kind", ownKind(name)).Set("phase", "end").SetOptional("detail", n.Item.ended()))
			}
		}
	case "thread/tokenUsage/updated":
		usage := brainwire.NewEvent("usage").Set("gen", d.gen).SetOptional("work", work).Set("total", d.session)
		read, models := threadTotal(n.TokenUsage, d.model)
		usable := read == "complete"
		if usable && (d.others || d.resumed) {
			read = "partial"
		}
		if usable {
			d.resumed = false
		}
		usage.Set("accounting", read)
		if read != "unavailable" {
			usage.Set("models", models)
		}
		return d.c.Emit(usage)
	case "model/rerouted":
		if brainwire.IsID(n.ToModel) {
			d.model = n.ToModel
		}
	case "turn/completed":
		return d.completed(n)
	}
	return nil
}

// holds records that the native turn `turnID` holds the post whose uuid
// Codex names: its first known post gives the turn its work.
func (d *driver) holds(turnID, uuid string) {
	p, ok := d.posts[uuid]
	if !ok || turnID == "" {
		return
	}
	t := d.turnOf(turnID)
	if t.work == "" {
		t.work = p.work
	}
	if !t.seen[p.id] && len(t.answered) < brainwire.MaxList {
		t.seen[p.id] = true
		t.answered = append(t.answered, p.id)
	}
}

func (d *driver) completed(n notice) error {
	id := n.Turn.ID
	work := d.workOf(id)
	t := d.turnOf(id)
	stop := stopEndTurn
	switch n.Turn.Status {
	case "completed":
	case "interrupted":
		stop = stopCancelled
	default:
		stop = stopError
		kind := "provider_error"
		var failure struct {
			Message string `json:"message"`
		}
		if n.Turn.Status == "failed" {
			kind = errorKind(n.Turn.Error)
			_ = json.Unmarshal(n.Turn.Error, &failure)
		}
		// The turn's error in Codex's own words follows the driver's kind.
		message := brainwire.Reason(turnSentence(kind, d.reached), []byte(failure.Message))
		if err := d.c.Emit(brainwire.NewEvent("error").Set("gen", d.gen).SetOptional("work", work).Set("type", kind).Set("message", message)); err != nil {
			return err
		}
	}
	delete(d.turns, id)
	if d.active == id {
		d.active = ""
	}
	answered := t.answered
	if answered == nil {
		answered = []string{}
	}
	return d.c.Emit(brainwire.NewEvent("idle").Set("gen", d.gen).SetOptional("work", work).Set("answered", answered).Set("stop", stop))
}

// messageID is a native message's id, or the driver's own name for one
// Codex named none the wire takes.
func (d *driver) messageID(id string) string {
	if brainwire.IsID(id) {
		return id
	}
	return "message-" + d.c.Boot
}

func (d *driver) Ended() error {
	status := d.h.Status
	// What the harness started in its group ends with it, before the driver
	// lets go of it.
	d.h.Stop()
	d.h = nil
	if status == 0 {
		status = 1
	}
	return brainwire.Fail(status, brainwire.WhyEnded, "the harness ended")
}

// leaveWait bounds the driver's leaving of its thread before the harness is
// closed, inside the grace the box gives a closed session.
const leaveWait = time.Second

// Close closes the harness, if one runs: the thread is Codex's to keep in
// its folder, and the next start resumes it. The driver leaves it in
// Codex's own way first, then closes the calls it holds and the harness.
// What ran apart is stopped, with its app-server.
func (d *driver) Close() {
	if d.aside != nil {
		close(d.aside.stop)
		<-d.aside.ended
		d.aside = nil
	}
	if d.h != nil && d.session != "" {
		d.leave()
	}
	d.closeTools()
	if d.h != nil {
		d.h.Stop()
		d.h = nil
	}
	d.waiting = nil
	d.session, d.admitted = "", ""
	d.others = false
	d.resumed = false
	d.reached = 0
	d.handing = ""
	d.active = ""
	d.turns = map[string]*turn{}
	d.own = map[string]string{}
	d.changing = map[string]string{}
	// What Codex waited on ends with it: the interrupt settles each its own
	// way, and nothing of one is written again.
	d.questions = map[string]*question{}
}

// leave interrupts the native turn under way (`turn/interrupt`), waits for
// its end, and leaves the thread (`thread/unsubscribe`), all within
// leaveWait. A harness that does not read holds neither the writes, each
// away from the loop, nor the bound.
func (d *driver) leave() {
	over := time.After(leaveWait)
	until := func(line []byte, ends func(rpc) bool) bool {
		go d.h.WriteUnchecked(line)
		for {
			select {
			case line := <-d.h.Lines:
				var m rpc
				if line == nil {
					return false
				}
				if json.Unmarshal(line, &m) == nil && ends(m) {
					return true
				}
			case <-d.h.Done:
				return false
			case <-over:
				return false
			}
		}
	}
	answers := func(m rpc, id string) bool { return m.Method == "" && string(m.ID) == `"`+id+`"` }
	if turn := d.active; turn != "" {
		id := d.nextID("interrupt")
		if !until(request(id, "turn/interrupt", map[string]any{"threadId": d.session, "turnId": turn}), func(m rpc) bool {
			var n notice
			return answers(m, id) && m.Error != nil ||
				m.Method == "turn/completed" && json.Unmarshal(m.Params, &n) == nil && n.Turn.ID == turn
		}) {
			return
		}
	}
	id := d.nextID("unsubscribe")
	until(request(id, "thread/unsubscribe", map[string]any{"threadId": d.session}), func(m rpc) bool { return answers(m, id) })
}

// closeTools closes the start's tool socket, if one stands, each call held
// answered.
func (d *driver) closeTools() {
	if d.sock != nil {
		d.sock.Close()
		d.sock = nil
	}
	d.tools, d.server, d.calls, d.early = nil, "", nil, nil
}
