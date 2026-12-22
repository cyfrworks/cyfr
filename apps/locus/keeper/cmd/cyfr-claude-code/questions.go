// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// What Claude Code asks its person in a turn, as the Agent SDK hands it to the
// bridge, carried on the wire as a `question` and answered by the person's
// `reply` alone, by the SDK's documented way, once. The driver answers nothing
// by itself.
//
//   - A permission (`canUseTool`, any tool but AskUserQuestion) is the
//     options the SDK documents for its callback (the SDK's "Handle approvals
//     and user input", "Respond to tool requests"), each named as that page
//     names it: Approve, the call allowed; Approve and remember, allowed with
//     the suggestions Claude Code gave that are an allow rule kept in the
//     person's own settings (`addRules`, `allow`, destination
//     `localSettings`, as that page's example keeps them), never one that sets
//     a mode or adds folders, offered only where there is one and Claude Code
//     does not say to leave the choice out; and Reject, the call denied with
//     that page's own message, after which Claude goes on.
//   - AskUserQuestion is one form with no words above its fields: a field
//     per question, the question said once as its title (its short header,
//     a label of Claude Code's own screen, is not passed on), a single pick
//     `enum` and a multi-select `enums`, each also taking the person's own
//     words; its answers go back as the
//     page's "Response format" says, keyed by the question, a multi-select's
//     labels joined with ", ". Declining denies the call.
//   - An MCP server's form (`onElicitation`, form mode) is a form, a field
//     per property of its schema; accept, decline and cancel are its
//     outcomes, so it can be declined.
//
// What none of these shapes carries (a form of URL mode, a schema of other
// types, a limit the wire does not carry, a question past the wire's bounds)
// ends the turn `asked`.

// rejected is the message a Reject gives Claude: the documentation's own.
const rejected = "User declined"

// question is one question carried and not yet answered or withdrawn: the
// bridge's id for it, its work, and the SDK's result for each of its options,
// or how its form's fields go back.
type question struct {
	bridge  string
	work    string
	results map[string]json.RawMessage
	fields  []field
	// answers says how a form's values go back: AskUserQuestion's
	// `updatedInput` with its questions, or an elicitation's `content`.
	asks json.RawMessage
	// replied says the person's reply was given and the bridge has not yet
	// said what became of it.
	replied bool
}

// field is one field of a form, its name on the wire and its key in what
// goes back.
type field struct {
	name, key string
	enums     bool
	required  bool
}

// asking is one `question` line of the bridge's.
type asking struct {
	ID      string          `json:"id"`
	Via     string          `json:"via"`
	Tool    string          `json:"tool"`
	Input   json.RawMessage `json:"input"`
	Context struct {
		Title                   string            `json:"title"`
		DisplayName             string            `json:"displayName"`
		Description             string            `json:"description"`
		DecisionReason          string            `json:"decisionReason"`
		Suggestions             []json.RawMessage `json:"suggestions"`
		SuppressAlwaysAllowRule bool              `json:"suppressAlwaysAllowRule"`
		AutoModeUnchecked       bool              `json:"autoModeUnchecked"`
	} `json:"context"`
	Request struct {
		Message string          `json:"message"`
		Mode    string          `json:"mode"`
		Schema  json.RawMessage `json:"requestedSchema"`
	} `json:"request"`
}

// carry makes the wire's question of one the bridge handed on, or false for
// one none of its shapes carries.
func (d *driver) carry(a asking, id string) (brainwire.Question, *question, bool) {
	q := brainwire.Question{Gen: int64(d.gen), Work: d.turnWork, ID: id}
	held := &question{bridge: a.ID, work: d.turnWork}
	var ok bool
	switch {
	case a.Via == "tool" && a.Tool == "AskUserQuestion":
		ok = askUserQuestion(a, &q, held)
	case a.Via == "tool":
		ok = permission(a, &q, held)
	case a.Via == "elicitation":
		ok = elicitation(a, &q, held)
	}
	return q, held, ok
}

func permission(a asking, q *brainwire.Question, held *question) bool {
	c := a.Context
	words := []string{}
	for _, w := range []string{cmpOr(c.Title, c.DisplayName), c.Description, c.DecisionReason} {
		if w != "" && !containsString(words, w) {
			words = append(words, w)
		}
	}
	q.Kind, q.Text = brainwire.QuestionPermission, strings.Join(words, "\n")
	q.About = &brainwire.About{Name: ownName(a.Tool), Kind: ownKind(a.Tool), Detail: brainwire.InputDetail(a.Input, "command", "file_path")}
	held.results = map[string]json.RawMessage{}
	add := func(id, label, is string, result any) {
		q.Options = append(q.Options, brainwire.Option{ID: id, Label: label, Is: is})
		held.results[id], _ = brainwire.Marshal(result)
	}
	add("approve", "Approve", brainwire.AllowOnce, map[string]any{"behavior": "allow"})
	var kept []json.RawMessage
	for _, s := range c.Suggestions {
		var rule struct {
			Type, Behavior, Destination string
		}
		if json.Unmarshal(s, &rule) == nil && rule.Type == "addRules" && rule.Behavior == "allow" && rule.Destination == "localSettings" {
			kept = append(kept, s)
		}
	}
	if len(kept) > 0 && !c.SuppressAlwaysAllowRule && !c.AutoModeUnchecked {
		add("remember", "Approve and remember", brainwire.AllowAlways, map[string]any{"behavior": "allow", "updatedPermissions": kept})
	}
	add("reject", "Reject", brainwire.RejectOnce, map[string]any{"behavior": "deny", "message": rejected})
	return q.Text != ""
}

func askUserQuestion(a asking, q *brainwire.Question, held *question) bool {
	var input struct {
		Questions []struct {
			Question    string `json:"question"`
			Header      string `json:"header"`
			MultiSelect bool   `json:"multiSelect"`
			Options     []struct {
				Label string `json:"label"`
			} `json:"options"`
		} `json:"questions"`
	}
	var whole map[string]json.RawMessage
	if json.Unmarshal(a.Input, &input) != nil || json.Unmarshal(a.Input, &whole) != nil || len(input.Questions) == 0 {
		return false
	}
	form := &brainwire.Form{}
	for i, one := range input.Questions {
		f := brainwire.Field{Name: fmt.Sprintf("q%d", i+1), Title: one.Question, Type: "enum", Required: true, Other: true}
		if one.MultiSelect {
			f.Type = "enums"
		}
		for _, o := range one.Options {
			f.Options = append(f.Options, brainwire.FieldOption{Value: o.Label, Label: o.Label})
		}
		form.Fields = append(form.Fields, f)
		held.fields = append(held.fields, field{name: f.Name, key: one.Question, enums: one.MultiSelect, required: true})
	}
	q.Kind, q.Form, q.Decline = brainwire.QuestionForm, form, true
	held.asks = whole["questions"]
	held.results = map[string]json.RawMessage{"declined": mustJSON(map[string]any{"behavior": "deny", "message": rejected})}
	return true
}

func elicitation(a asking, q *brainwire.Question, held *question) bool {
	r := a.Request
	if r.Mode == "url" || len(r.Schema) == 0 {
		return false
	}
	var schema struct {
		Type       string                     `json:"type"`
		Properties map[string]json.RawMessage `json:"properties"`
		Required   []string                   `json:"required"`
	}
	if json.Unmarshal(r.Schema, &schema) != nil || schema.Type != "object" {
		return false
	}
	var whole map[string]json.RawMessage
	_ = json.Unmarshal(r.Schema, &whole)
	form := &brainwire.Form{}
	for _, key := range orderedKeys(whole["properties"]) {
		var p property
		if json.Unmarshal(schema.Properties[key], &p) != nil || !carried(schema.Properties[key]) {
			return false
		}
		f, ok := p.field(key)
		if !ok {
			return false
		}
		f.Required = containsString(schema.Required, key)
		form.Fields = append(form.Fields, f)
		held.fields = append(held.fields, field{name: key, key: key, required: f.Required})
	}
	q.Kind, q.Text, q.Form, q.Decline = brainwire.QuestionForm, r.Message, form, true
	held.results = map[string]json.RawMessage{"declined": mustJSON(map[string]any{"action": "decline"})}
	return len(form.Fields) > 0 && q.Text != ""
}

// property is one property of an elicitation's schema, as MCP's
// `requestedSchema` documents them.
type property struct {
	// Limits are what MCP's schema documents beyond a field's type: a
	// number's least and most, a text's least and most length and its format,
	// a multi-pick's least and most count. A count that is no whole number
	// does not read.
	Minimum   *float64 `json:"minimum"`
	Maximum   *float64 `json:"maximum"`
	MinLength *int64   `json:"minLength"`
	MaxLength *int64   `json:"maxLength"`
	MinItems  *int64   `json:"minItems"`
	MaxItems  *int64   `json:"maxItems"`

	Type        string   `json:"type"`
	Title       string   `json:"title"`
	Description string   `json:"description"`
	Format      string   `json:"format"`
	Enum        []string `json:"enum"`
	EnumNames   []string `json:"enumNames"`
	OneOf       []choice `json:"oneOf"`
	Items       *struct {
		Enum  []string `json:"enum"`
		AnyOf []choice `json:"anyOf"`
	} `json:"items"`
}

// choice is an enum's option given with its own title.
type choice struct {
	Const string `json:"const"`
	Title string `json:"title"`
}

// documented are the members of a property, and of its items, that the wire
// carries or that are no limit (`default`, a value it starts with): any other
// is a limit of a kind the wire does not carry, such as a pattern or a step.
var documented = map[string]bool{"type": true, "title": true, "description": true, "format": true, "enum": true, "enumNames": true,
	"oneOf": true, "items": true, "anyOf": true, "minimum": true, "maximum": true, "minLength": true, "maxLength": true,
	"minItems": true, "maxItems": true, "default": true}

// formats are the formats the wire carries; `password` is a secret.
var formats = map[string]bool{"email": true, "uri": true, "date": true, "date-time": true}

// carried says whether every member of a property, and of its items, is one
// the wire carries or no limit.
func carried(raw json.RawMessage) bool {
	var members map[string]json.RawMessage
	if json.Unmarshal(raw, &members) != nil {
		return false
	}
	for name, value := range members {
		if !documented[name] || name == "items" && !carried(value) {
			return false
		}
	}
	return true
}

func (p property) field(key string) (brainwire.Field, bool) {
	f := brainwire.Field{Name: key, Title: cmpOr(p.Title, key), Description: p.Description,
		Minimum: p.Minimum, Maximum: p.Maximum, MinLength: p.MinLength, MaxLength: p.MaxLength, MinItems: p.MinItems, MaxItems: p.MaxItems}
	// A limit the wire does not carry is never dropped: the question is not
	// carried, and ends the turn asked. One beside a type the wire does not
	// take it with is refused by the wire the same way (Conn.Ask).
	switch {
	case p.Format == "password":
		f.Secret = true
	case formats[p.Format]:
		f.Format = p.Format
	case p.Format != "":
		return f, false
	}
	options := func(values, names []string, given []choice) []brainwire.FieldOption {
		out := []brainwire.FieldOption{}
		for i, v := range values {
			label := v
			if i < len(names) {
				label = names[i]
			}
			out = append(out, brainwire.FieldOption{Value: v, Label: label})
		}
		for _, c := range given {
			out = append(out, brainwire.FieldOption{Value: c.Const, Label: cmpOr(c.Title, c.Const)})
		}
		return out
	}
	switch {
	case p.Type == "string" && (len(p.Enum) > 0 || len(p.OneOf) > 0):
		f.Type, f.Options = "enum", options(p.Enum, p.EnumNames, p.OneOf)
	case p.Type == "string":
		f.Type = "string"
	case p.Type == "number" || p.Type == "integer" || p.Type == "boolean":
		f.Type = p.Type
	case p.Type == "array" && p.Items != nil && (len(p.Items.Enum) > 0 || len(p.Items.AnyOf) > 0):
		f.Type, f.Options = "enums", options(p.Items.Enum, nil, p.Items.AnyOf)
	default:
		return f, false
	}
	return f, true
}

// result is the SDK's result for the person's reply to `q`, or the sentence
// that refuses a reply that does not fit it.
func (q *question) result(r brainwire.Reply) (json.RawMessage, string) {
	switch r.Outcome {
	case brainwire.Chosen:
		if result, ok := q.results[r.Choice]; ok && r.Choice != "declined" {
			return result, ""
		}
		return nil, "Claude Code did not offer that choice."
	case brainwire.Declined:
		if result, ok := q.results["declined"]; ok {
			return result, ""
		}
		return nil, "Claude Code offers no way to decline that question."
	}
	if q.fields == nil {
		return nil, "Claude Code asked for no form."
	}
	for name, raw := range r.Form {
		if !q.asked(name) || string(raw) == "null" {
			return nil, "The form holds an answer Claude Code did not ask for."
		}
	}
	values := map[string]any{}
	for _, f := range q.fields {
		raw, given := r.Form[f.name]
		switch {
		case !given && f.required:
			return nil, "The form is missing an answer Claude Code needs."
		case !given:
			continue
		case q.asks != nil && f.enums:
			var picked []string
			if json.Unmarshal(raw, &picked) != nil {
				return nil, "The form does not fit Claude Code's question."
			}
			values[f.key] = strings.Join(picked, ", ")
		case q.asks != nil:
			var said string
			if json.Unmarshal(raw, &said) != nil {
				return nil, "The form does not fit Claude Code's question."
			}
			values[f.key] = said
		default:
			values[f.key] = raw
		}
	}
	if q.asks != nil {
		return mustJSON(map[string]any{"behavior": "allow", "updatedInput": map[string]any{"questions": q.asks, "answers": values}}), ""
	}
	return mustJSON(map[string]any{"action": "accept", "content": values}), ""
}

// question carries one question of the bridge's, or ends the turn `asked`
// when it cannot.
func (d *driver) question(a asking) error {
	if d.starting != nil {
		return askedEnd()
	}
	if d.asked {
		return nil
	}
	d.questions++
	id := fmt.Sprintf("question-%d", d.questions)
	q, held, ok := d.carry(a, id)
	if ok {
		err := d.c.Ask(q)
		if err != brainwire.ErrNotCarried {
			if err == nil {
				d.waiting[id] = held
			}
			return err
		}
	}
	// Nobody answers it: the turn is stopped the program's way.
	d.asked, d.due = true, time.Now().Add(askedWait)
	return d.h.Write(job(map[string]any{"op": "interrupt"}))
}

// reply gives the person's reply to the program, once, and answers it once
// the bridge has said the program took it.
func (d *driver) reply(r brainwire.Reply) error {
	q, ok := d.waiting[r.Question]
	if !ok || q.replied || !d.running() {
		return d.c.Refuse(r.ID, "Claude Code no longer waits on that question.")
	}
	result, refusal := q.result(r)
	if refusal != "" {
		return d.c.Refuse(r.ID, refusal)
	}
	// The question stays until the bridge says what became of it, so that a
	// withdrawal meanwhile is still said.
	q.replied = true
	d.replies[q.bridge] = r.ID
	return d.h.Write(job(map[string]any{"op": "answer", "id": q.bridge, "result": result}))
}

// answered answers the reply the bridge gave: the program took it, or no
// longer waited on its question.
func (d *driver) answered(bridge string, gone bool) error {
	for wire, q := range d.waiting {
		if q.bridge == bridge {
			delete(d.waiting, wire)
		}
	}
	id, ok := d.replies[bridge]
	if !ok {
		return nil
	}
	delete(d.replies, bridge)
	if gone {
		return d.c.Refuse(id, "Claude Code no longer waits on that question.")
	}
	return d.c.Accept(id)
}

// withdrawn says that the program stopped waiting on a question by itself.
func (d *driver) withdrawn(bridge string) error {
	for id, q := range d.waiting {
		if q.bridge == bridge {
			delete(d.waiting, id)
			if d.asked {
				return nil
			}
			return d.c.Unasked(int64(d.gen), q.work, id)
		}
	}
	return nil
}

// asked says whether the form has a field `name`.
func (q *question) asked(name string) bool {
	for _, f := range q.fields {
		if f.name == name {
			return true
		}
	}
	return false
}

func mustJSON(v any) json.RawMessage {
	line, _ := brainwire.Marshal(v)
	return line
}

func cmpOr(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func containsString(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

// orderedKeys are an object's keys in the order it gives them.
func orderedKeys(raw json.RawMessage) []string {
	decoder := json.NewDecoder(bytes.NewReader(raw))
	if t, err := decoder.Token(); err != nil || t != json.Delim('{') {
		return nil
	}
	var keys []string
	for decoder.More() {
		t, err := decoder.Token()
		if err != nil {
			return nil
		}
		keys = append(keys, t.(string))
		var skip json.RawMessage
		if decoder.Decode(&skip) != nil {
			return nil
		}
	}
	return keys
}
