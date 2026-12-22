// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// A program's questions to its person during a turn, carried to the person
// and back by ACP's documented requests alone: `session/request_permission`
// (the tool-calls page: options the program gives, each with ACP's kind, and
// an answer that selects one) and `elicitation/create` in form mode (the
// elicitation page: a flat schema, and accept with the content, decline or
// cancel). Each goes out as one wire `question` in the program's words and
// options, in its order, and the driver waits: nothing answers it but the
// person's `reply`, written once, but for the program's prompt for a call of
// CYFR's own server (settleOwnServer). A question the wire cannot carry, or
// one outside a turn, ends the session `asked` (asks). The program withdraws
// one by ACP's `$/cancel_request` (`unasked`); one the turn's end leaves
// open is unasked too, and answered as cancelled, since the program waits on
// it no longer. A Stop, a close, the program's death or a lost holder
// cancels each with the turn (leave), and nothing of one is replayed.
//
// A form's values pass through: read from the `reply`, checked against the
// form's fields and written to the program, never kept, logged or said in a
// refusal.

// waiting is a question carried and not yet replied to, unasked or ended:
// the program's request id and method, the option ids a permission offers
// and a form's fields.
type waiting struct {
	id      json.RawMessage
	method  string
	seq     uint64
	options []string
	fields  []brainwire.Field
}

// errNotCarried is a question the driver cannot put in the wire's shapes.
var errNotCarried = errors.New("not carried")

// carry carries one question of the program's, settles the one the switch
// settles, or ends the session at one it cannot carry.
func (d *driver) carry(m rpc) error {
	if d.turn == nil {
		return d.asks(m)
	}
	q := brainwire.Question{Gen: int64(d.gen), Work: d.turn.work}
	held := &waiting{id: m.ID, method: m.Method}
	var err error
	if m.Method == "elicitation/create" {
		err = d.form(m.Params, &q, held)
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

// property is what the driver reads of one property of a form's schema,
// ACP's restricted JSON Schema.
type property struct {
	Type        string   `json:"type"`
	Title       string   `json:"title"`
	Description string   `json:"description"`
	Enum        []string `json:"enum"`
	OneOf       []titled `json:"oneOf"`
	Items       *struct {
		Type  string   `json:"type"`
		Enum  []string `json:"enum"`
		AnyOf []titled `json:"anyOf"`
	} `json:"items"`
	// The limits ACP's schema documents: a number's least and most, a
	// text's least and most length, its pattern and its format, a pick of
	// several's least and most count.
	Minimum   *float64 `json:"minimum"`
	Maximum   *float64 `json:"maximum"`
	MinLength *int64   `json:"minLength"`
	MaxLength *int64   `json:"maxLength"`
	Pattern   *string  `json:"pattern"`
	Format    *string  `json:"format"`
	MinItems  *int64   `json:"minItems"`
	MaxItems  *int64   `json:"maxItems"`
}

// formats are the string formats ACP's schema documents, each one the
// wire's field carries.
var formats = map[string]bool{"email": true, "uri": true, "date": true, "date-time": true}

// limited says the property sets a limit the wire's field does not carry, a
// pattern or a format ACP does not document: a form with one is not
// carried, so that no limit of the program's is dropped on the way to the
// person.
func (p property) limited() bool {
	return p.Pattern != nil || p.Format != nil && !formats[*p.Format]
}

type titled struct {
	Const string `json:"const"`
	Title string `json:"title"`
}

// form reads an `elicitation/create` in form mode as a form question: its
// text the program's message, a field per property in the schema's order,
// and decline, which ACP documents beside accept and cancel. A field type
// ACP's schema does not list is not carried.
func (d *driver) form(params json.RawMessage, q *brainwire.Question, held *waiting) error {
	var e struct {
		SessionID string          `json:"sessionId"`
		Mode      string          `json:"mode"`
		Message   string          `json:"message"`
		Schema    json.RawMessage `json:"requestedSchema"`
	}
	if json.Unmarshal(params, &e) != nil {
		return errNotCarried
	}
	if e.Mode != "form" {
		return errUnadvertised
	}
	if e.SessionID != d.session {
		return errNotCarried
	}
	var schema struct {
		Properties json.RawMessage `json:"properties"`
		Required   []string        `json:"required"`
	}
	if json.Unmarshal(e.Schema, &schema) != nil {
		return errNotCarried
	}
	names, props, err := orderedProperties(schema.Properties)
	if err != nil || len(names) == 0 {
		return errNotCarried
	}
	form := &brainwire.Form{}
	for i, name := range names {
		f, ok := field(name, props[i])
		if !ok {
			return errNotCarried
		}
		f.Required = slices.Contains(schema.Required, name)
		form.Fields = append(form.Fields, f)
	}
	q.Kind, q.Text, q.Form, q.Decline = brainwire.QuestionForm, e.Message, form, true
	held.fields = form.Fields
	return nil
}

// field is one property as a wire field: a string, or with its `enum` or
// titled `oneOf` a pick of one; a number, an integer or a boolean; an array
// of a string `enum` or titled `anyOf` a pick of several; each with the
// limits ACP documents for it. A property with a limit the wire does not
// carry is none (limited).
func field(name string, p property) (brainwire.Field, bool) {
	if p.limited() {
		return brainwire.Field{}, false
	}
	// Each limit goes out beside its type, as the program set it; one beside
	// another type, or a least above its most, is not a form the wire takes
	// (Conn.Ask), and the session ends asked.
	f := brainwire.Field{Name: name, Title: p.Title, Description: p.Description, Type: p.Type,
		Minimum: p.Minimum, Maximum: p.Maximum, MinLength: p.MinLength, MaxLength: p.MaxLength, MinItems: p.MinItems, MaxItems: p.MaxItems}
	if p.Format != nil {
		f.Format = *p.Format
	}
	if f.Title == "" {
		f.Title = name
	}
	pick := func(plain []string, named []titled) bool {
		for _, v := range plain {
			f.Options = append(f.Options, brainwire.FieldOption{Value: v, Label: v})
		}
		for _, o := range named {
			label := o.Title
			if label == "" {
				label = o.Const
			}
			f.Options = append(f.Options, brainwire.FieldOption{Value: o.Const, Label: label})
		}
		return len(f.Options) > 0
	}
	switch p.Type {
	case "string":
		if len(p.Enum) > 0 || len(p.OneOf) > 0 {
			f.Type = "enum"
			return f, pick(p.Enum, p.OneOf)
		}
		return f, true
	case "number", "integer", "boolean":
		return f, true
	case "array":
		f.Type = "enums"
		return f, p.Items != nil && (p.Items.Type == "" || p.Items.Type == "string") && pick(p.Items.Enum, p.Items.AnyOf)
	}
	return f, false
}

// orderedProperties reads a schema's properties in the order the program
// wrote them, since a form shows its fields in that order.
func orderedProperties(raw json.RawMessage) ([]string, []property, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	if t, err := dec.Token(); err != nil || t != json.Delim('{') {
		return nil, nil, errNotCarried
	}
	var names []string
	var props []property
	for dec.More() {
		t, err := dec.Token()
		name, ok := t.(string)
		if err != nil || !ok || slices.Contains(names, name) {
			return nil, nil, errNotCarried
		}
		var p property
		if err := dec.Decode(&p); err != nil {
			return nil, nil, errNotCarried
		}
		names, props = append(names, name), append(props, p)
	}
	return names, props, nil
}

// reply returns the person's reply to the program, by the answer its
// request documents, once: the option chosen, the form as filled, or the
// form declined. A reply that does not fit the question, or to one the
// program waits on no longer, is refused and nothing is written.
func (d *driver) reply(r brainwire.Reply) error {
	held, ok := d.questions[r.Question]
	if !ok || d.h == nil {
		return d.c.Refuse(r.ID, d.p.title+" no longer waits on that question.")
	}
	var result any
	switch {
	case held.method == "session/request_permission" && r.Outcome == "chosen" && slices.Contains(held.options, r.Choice):
		result = selected(r.Choice)
	case held.method == "elicitation/create" && r.Outcome == "declined":
		result = map[string]any{"action": "decline"}
	case held.method == "elicitation/create" && r.Outcome == "submitted":
		content, ok := filled(held.fields, r.Form)
		if !ok {
			return d.c.Refuse(r.ID, "That answer does not fit the form "+d.p.title+" asked.")
		}
		result = map[string]any{"action": "accept", "content": content}
	default:
		return d.c.Refuse(r.ID, "That reply is not one "+d.p.title+"'s question takes.")
	}
	delete(d.questions, r.Question)
	if err := d.h.Write(answerLine(held.id, result)); err != nil {
		return err
	}
	return d.c.Accept(r.ID)
}

// filled checks a form's values against its fields: each value of a field
// the form has, of that field's type, a pick among its options, and every
// required field given.
func filled(fields []brainwire.Field, values map[string]json.RawMessage) (map[string]json.RawMessage, bool) {
	for name := range values {
		if !slices.ContainsFunc(fields, func(f brainwire.Field) bool { return f.Name == name }) {
			return nil, false
		}
	}
	for _, f := range fields {
		raw, given := values[f.Name]
		if !given {
			if f.Required {
				return nil, false
			}
			continue
		}
		if !fits(f, raw) {
			return nil, false
		}
	}
	return values, true
}

func fits(f brainwire.Field, raw json.RawMessage) bool {
	offered := func(v string) bool {
		return slices.ContainsFunc(f.Options, func(o brainwire.FieldOption) bool { return o.Value == v })
	}
	switch f.Type {
	case "string":
		var s string
		return json.Unmarshal(raw, &s) == nil && raw[0] == '"'
	case "enum":
		var s string
		return json.Unmarshal(raw, &s) == nil && raw[0] == '"' && offered(s)
	case "enums":
		var picks []string
		if json.Unmarshal(raw, &picks) != nil || raw[0] != '[' {
			return false
		}
		for i, v := range picks {
			if !offered(v) || slices.Contains(picks[:i], v) {
				return false
			}
		}
		return true
	case "number", "integer":
		var n float64
		if json.Unmarshal(raw, &n) != nil || raw[0] == '"' || raw[0] == 'n' {
			return false
		}
		return f.Type == "number" || n == math.Trunc(n)
	case "boolean":
		var b bool
		return json.Unmarshal(raw, &b) == nil && (raw[0] == 't' || raw[0] == 'f')
	}
	return false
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
			return d.c.Unasked(int64(d.gen), d.workOf(), id)
		}
	}
	return nil
}

// workOf is the work of the turn under way, "" for none.
func (d *driver) workOf() string {
	if d.turn == nil {
		return ""
	}
	return d.turn.work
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
		if err := d.c.Unasked(int64(d.gen), d.workOf(), id); err != nil {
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
