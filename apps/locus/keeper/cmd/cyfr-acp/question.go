// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"slices"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// A program's questions to its person during a turn, carried to the holder
// and back by ACP's documented requests alone: `session/request_permission`
// (the tool-calls page: options the program gives, each with ACP's kind, and
// an answer that selects one) and `elicitation/create` in form mode (the
// elicitation page: a message and a schema, and accept with the content,
// decline or cancel). Each goes out as one wire `question`: a permission in the
// program's words and options, in its order, and a form with its message
// alone, since nobody fills one in. The driver gives the holder's `reply` once.
// It settles the program's prompt for a call of CYFR's own server through
// settleOwnServer. A permission the wire cannot carry, and a question of
// another session than the turn's, ends the session `asked` (asks). The
// program withdraws one by ACP's `$/cancel_request` (`unasked`); one the
// turn's end leaves open is unasked too, and answered as cancelled, since the
// program waits on it no longer. A Stop, a close, the program's death or a lost
// holder cancels each with the turn (leave), and nothing of one is replayed.

// waiting is a question carried and not yet replied to, unasked or ended:
// the program's request id and method, and the option ids a permission
// offers.
type waiting struct {
	id      json.RawMessage
	method  string
	seq     uint64
	options []string
}

// errNotCarried is a question the driver cannot put in the wire's shapes.
var errNotCarried = errors.New("not carried")

// carry carries one question of the program's, settles the one the switch
// settles, or ends the session at one it cannot carry.
func (d *driver) carry(m rpc) error {
	d.begun()
	q := brainwire.Question{}
	held := &waiting{id: m.ID, method: m.Method}
	var err error
	if m.Method == "elicitation/create" {
		q, err = d.form(m.Params)
	} else {
		settled, asked := d.permission(m, &q, held)
		if settled {
			return asked
		}
		err = asked
	}
	switch {
	case errors.Is(err, errUnadvertised):
		// ACP's answer to a mode the client did not advertise.
		return d.h.Write(errorLine(m.ID, codeInvalidParams, "CYFR shows forms alone"))
	case err != nil:
		return d.asks(m)
	}
	// What the turn said before the question is stored before it.
	if err := d.saidBeforeCall(); err != nil {
		return err
	}
	d.carried++
	q.ID, held.seq = fmt.Sprintf("q%d-%s", d.carried, d.c.Boot), d.carried
	if err := d.c.Ask(q); errors.Is(err, brainwire.ErrNotCarried) {
		return d.asks(m)
	} else if err != nil {
		return err
	}
	if d.questions == nil {
		d.questions = map[string]*waiting{}
	}
	d.questions[q.ID] = held
	return nil
}

// permission reads a `session/request_permission` as a permission question:
// its text the tool call's title, its options exactly as given, each `is`
// by ACP's kind, `about` the call as `own` names it, and no decline, since
// ACP documents none beside the options. A call of CYFR's own server is
// settled where settleOwnServer says so, by the program's own allow-once
// option, and says so.
func (d *driver) permission(m rpc, q *brainwire.Question, held *waiting) (settled bool, err error) {
	var p struct {
		SessionID string   `json:"sessionId"`
		ToolCall  toolCall `json:"toolCall"`
		Options   []struct {
			ID   string `json:"optionId"`
			Name string `json:"name"`
			Kind string `json:"kind"`
		} `json:"options"`
	}
	if json.Unmarshal(m.Params, &p) != nil || p.SessionID != d.session || len(p.Options) == 0 {
		return false, errNotCarried
	}
	u := p.ToolCall
	ours := d.cyfrs(u)
	if ours && settleOwnServer {
		for _, o := range p.Options {
			if o.Kind == "allow_once" {
				return true, d.h.Write(answerLine(m.ID, selected(o.ID)))
			}
		}
	}
	call := &ownCall{kind: u.Kind}
	text := u.Title
	if known, ok := d.own[u.ID]; ok {
		call = &ownCall{kind: known.kind, name: known.name, named: known.named}
		// ACP's own example names the call by its id alone, its title given
		// by the update before.
		if text == "" {
			text = known.title
		}
	}
	if u.Kind != "" {
		call.kind = u.Kind
	}
	_, says := ownKinds[u.Kind]
	call.named = call.named || u.Name != "" || says
	call.name = d.ownName(call, u)
	q.About = &brainwire.About{Name: call.name, Kind: ownKind(call)}
	// What a call of CYFR's runs is never shown as the program's (own.go).
	if !ours {
		q.About.Detail = call.detail(d.runs(u))
	}
	q.Kind, q.Text = brainwire.QuestionPermission, text
	for _, o := range p.Options {
		is, ok := optionKinds[o.Kind]
		if !ok {
			is = brainwire.OptionOther
		}
		q.Options = append(q.Options, brainwire.Option{ID: o.ID, Label: o.Name, Is: is})
		held.options = append(held.options, o.ID)
	}
	return false, nil
}

// optionKinds are ACP's permission option kinds as the wire names them, one
// to one; a kind ACP does not name is other.
var optionKinds = map[string]string{"allow_once": brainwire.AllowOnce, "allow_always": brainwire.AllowAlways,
	"reject_once": brainwire.RejectOnce, "reject_always": brainwire.RejectAlways}

func selected(option string) map[string]any {
	return map[string]any{"outcome": map[string]any{"outcome": "selected", "optionId": option}}
}

// errUnadvertised is an elicitation of a mode the driver does not advertise.
var errUnadvertised = errors.New("a mode not advertised")

// form reads an `elicitation/create` in form mode as a form question, its
// words the program's message and nothing of its schema. ACP documents decline
// beside accept and cancel.
func (d *driver) form(params json.RawMessage) (brainwire.Question, error) {
	var e struct {
		SessionID string `json:"sessionId"`
		Mode      string `json:"mode"`
		Message   string `json:"message"`
	}
	_ = json.Unmarshal(params, &e)
	switch {
	case e.Mode != "form":
		return brainwire.Question{}, errUnadvertised
	case e.SessionID != d.session:
		return brainwire.Question{}, errNotCarried
	}
	return brainwire.FormQuestion(e.Message), nil
}

// reply returns the holder's reply to the program, by the answer its
// request documents, once: the option chosen, or the form declined. A reply
// that does not fit the question, or to one the program waits on no longer, is
// refused and nothing is written.
func (d *driver) reply(r brainwire.Reply) error {
	held, ok := d.questions[r.Question]
	if !ok || d.h == nil {
		return d.c.Refuse(r.ID, d.p.title+" no longer waits on that question.")
	}
	var result any
	switch {
	case held.method == "session/request_permission" && r.Outcome == brainwire.Chosen && slices.Contains(held.options, r.Choice):
		result = selected(r.Choice)
	case held.method == "elicitation/create" && r.Outcome == brainwire.Declined:
		result = map[string]any{"action": "decline"}
	default:
		return d.c.Refuse(r.ID, "That reply is not one "+d.p.title+"'s question takes.")
	}
	delete(d.questions, r.Question)
	if err := d.h.Write(answerLine(held.id, result)); err != nil {
		return err
	}
	return d.c.Accept(r.ID)
}

// withdrawn reads ACP's `$/cancel_request` of a question the program asked:
// it waits on it no longer, which the person is told, and the request is
// answered as ACP requires of the side that receives the cancel, with the
// error of a request cancelled.
func (d *driver) withdrawn(params json.RawMessage) error {
	var c struct {
		ID json.RawMessage `json:"requestId"`
	}
	if json.Unmarshal(params, &c) != nil {
		return nil
	}
	for id, held := range d.questions {
		if sameID(held.id, c.ID) {
			delete(d.questions, id)
			if err := d.h.Write(errorLine(held.id, codeRequestCancelled, "Request cancelled")); err != nil {
				return err
			}
			return d.c.Unasked(id)
		}
	}
	return nil
}

// unaskAll says each question still carried is no longer waited on, at the
// turn's end, and answers it as cancelled, the answer of a turn that asks
// nothing more.
func (d *driver) unaskAll() error {
	ids := make([]string, 0, len(d.questions))
	for id := range d.questions {
		ids = append(ids, id)
	}
	slices.SortFunc(ids, func(a, b string) int { return int(d.questions[a].seq) - int(d.questions[b].seq) })
	for _, id := range ids {
		held := d.questions[id]
		delete(d.questions, id)
		if err := d.h.Write(cancelledLine(rpc{ID: held.id, Method: held.method})); err != nil {
			return err
		}
		if err := d.c.Unasked(id); err != nil {
			return err
		}
	}
	return nil
}

// sameID says two JSON-RPC ids are one: of one type and one value, so the
// number 7 and the string "7" are two (ACP's RequestId).
func sameID(a, b json.RawMessage) bool {
	var x, y bytes.Buffer
	return json.Compact(&x, a) == nil && json.Compact(&y, b) == nil && bytes.Equal(x.Bytes(), y.Bytes())
}
