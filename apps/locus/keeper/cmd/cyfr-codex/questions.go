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
	"strconv"
	"strings"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// What Codex asks its person in a turn reaches them as the wire's
// `question`, and their `reply` goes back as the answer to Codex's request,
// once. Codex asks by four requests of its app-server (0.167.0 to 0.179.0):
// a command's approval and a file change's, a grant of more permissions,
// and an MCP elicitation, a server's form or Codex's own approval of an
// MCP server's tool. The options are the ones Codex offers, in its order,
// each worded as Codex's own terminal words it (its approval overlay, the
// same at both versions) and each `is` read from what the decision is
// documented to do. Under the row's access, never asking, Codex puts none
// of these to its client: it declines a form itself and settles the rest
// by its policy. They come when the policy Codex runs under asks, as an
// administrator's requirements (`/etc/codex/requirements.toml`) can make
// it whatever the row asks for.

// question is a question of Codex's waiting for its person: Codex's request
// it answers, the thread and turn it came in, and, by option id, the answer
// each option writes; a form's fields, and the answer a decline writes.
type question struct {
	request            json.RawMessage
	thread, turn, work string
	answers            []any
	form               bool
	decline            any
	declineAllowed     bool
}

// errExperimental is a request of Codex's own marking as experimental: the
// driver relies on none, and ends `asked`.
var errExperimental = errors.New("a request Codex marks experimental")

// asked carries Codex's request `m`, which asks the person something, as a
// question of the work whose turn it came in, or ends the driver `asked`
// for one the wire cannot carry.
func (d *driver) asked(m rpc) error {
	var where struct {
		ThreadID string `json:"threadId"`
		TurnID   string `json:"turnId"`
	}
	_ = json.Unmarshal(m.Params, &where)
	q, held, err := d.questionOf(m.Method, m.Params)
	if err == nil {
		d.questionsAsked++
		q.ID = fmt.Sprintf("question-%d", d.questionsAsked)
		q.Gen = int64(d.gen)
		q.Work = d.workOf(where.TurnID)
		if where.ThreadID != d.session {
			// A sub-agent's turn is the session's turn under way.
			q.Work = d.workOf(d.active)
		}
		err = d.c.Ask(q)
	}
	if errors.Is(err, brainwire.ErrNotCarried) || errors.Is(err, errExperimental) {
		return brainwire.Fail(1, brainwire.WhyAsked, "OpenAI Codex asked the person something CYFR cannot carry: "+m.Method)
	}
	if err != nil {
		return err
	}
	held.request, held.thread, held.turn, held.work = m.ID, where.ThreadID, where.TurnID, q.Work
	d.questions[q.ID] = held
	return nil
}

// questionOf is Codex's request as the wire's question, and what each of
// its answers writes.
func (d *driver) questionOf(method string, params json.RawMessage) (brainwire.Question, *question, error) {
	switch method {
	case "item/commandExecution/requestApproval":
		return commandApproval(params)
	case "item/fileChange/requestApproval":
		return d.fileApproval(params)
	case "item/permissions/requestApproval":
		return permissionsApproval(params)
	case "mcpServer/elicitation/request":
		return elicitation(params)
	case "item/tool/requestUserInput":
		return brainwire.Question{}, nil, errExperimental
	}
	return brainwire.Question{}, nil, brainwire.ErrNotCarried
}

// words is a request's title in Codex's words, then its reason, the
// model's own, when it gives one.
func words(title, reason string) string {
	if reason = strings.TrimSpace(reason); reason != "" {
		return title + "\n" + reason
	}
	return title
}

// option is one option of a permission: its label and what it is, and the
// answer it writes.
type option struct {
	label, is string
	answer    any
}

func permission(text string, about *brainwire.About, options []option) (brainwire.Question, *question, error) {
	q := brainwire.Question{Kind: brainwire.QuestionPermission, Text: text, About: about}
	held := &question{}
	for n, o := range options {
		q.Options = append(q.Options, brainwire.Option{ID: strconv.Itoa(n), Label: o.label, Is: o.is})
		held.answers = append(held.answers, o.answer)
	}
	return q, held, nil
}

// commandApproval is a command's approval: the decisions Codex offers
// (`availableDecisions`, which it sends at both versions though its schema
// marks the member experimental), each answered as itself. A request that
// offers none, or one this driver has no words for, is not carried.
func commandApproval(params json.RawMessage) (brainwire.Question, *question, error) {
	var p struct {
		Kind    string `json:"kind"`
		Reason  string `json:"reason"`
		Command string `json:"command"`
		Network *struct {
			Host string `json:"host"`
		} `json:"networkApprovalContext"`
	}
	var raw struct {
		Available *[]json.RawMessage `json:"availableDecisions"`
	}
	if json.Unmarshal(params, &p) != nil || json.Unmarshal(params, &raw) != nil || raw.Available == nil {
		return brainwire.Question{}, nil, brainwire.ErrNotCarried
	}
	title := "Would you like to run the following command?"
	switch {
	case p.Kind == "writeStdin":
		title = "Would you like to send input to the existing terminal?"
	case p.Kind != "" && p.Kind != "command":
		return brainwire.Question{}, nil, brainwire.ErrNotCarried
	case p.Network != nil:
		title = fmt.Sprintf("Do you want to approve network access to %q?", p.Network.Host)
	}
	var options []option
	for _, decision := range *raw.Available {
		o, ok := commandOption(decision, p.Network != nil)
		if !ok {
			return brainwire.Question{}, nil, brainwire.ErrNotCarried
		}
		options = append(options, o)
	}
	about := &brainwire.About{Name: "commandExecution", Kind: brainwire.KindRun, Detail: brainwire.Detail(p.Command)}
	return permission(words(title, p.Reason), about, options)
}

// commandOption is one of a command's decisions, worded and placed by what
// it is documented to do: once, for the session, a rule kept for later
// commands, a rule for a host, or a refusal that goes on or stops the turn.
func commandOption(decision json.RawMessage, network bool) (option, bool) {
	answer := map[string]any{"decision": decision}
	var plain string
	if json.Unmarshal(decision, &plain) == nil {
		switch plain {
		case "accept":
			if network {
				return option{"Yes, just this once", brainwire.AllowOnce, answer}, true
			}
			return option{"Yes, proceed", brainwire.AllowOnce, answer}, true
		case "acceptForSession":
			if network {
				return option{"Yes, and allow this host for this conversation", brainwire.AllowAlways, answer}, true
			}
			return option{"Yes, and don't ask again for this command in this session", brainwire.AllowAlways, answer}, true
		case "decline":
			return option{"No, continue without running it", brainwire.RejectOnce, answer}, true
		case "cancel":
			return option{"No, and tell Codex what to do differently", brainwire.RejectOnce, answer}, true
		}
		return option{}, false
	}
	var amended struct {
		Execpolicy *struct {
			Amendment []string `json:"execpolicy_amendment"`
		} `json:"acceptWithExecpolicyAmendment"`
		Network *struct {
			Amendment struct {
				Action string `json:"action"`
			} `json:"network_policy_amendment"`
		} `json:"applyNetworkPolicyAmendment"`
	}
	if json.Unmarshal(decision, &amended) != nil {
		return option{}, false
	}
	switch {
	case amended.Execpolicy != nil && len(amended.Execpolicy.Amendment) > 0:
		prefix := strings.Join(amended.Execpolicy.Amendment, " ")
		return option{"Yes, and don't ask again for commands that start with `" + prefix + "`", brainwire.AllowAlways, answer}, true
	case amended.Network != nil && amended.Network.Amendment.Action == "allow":
		return option{"Yes, and allow this host in the future", brainwire.AllowAlways, answer}, true
	case amended.Network != nil && amended.Network.Amendment.Action == "deny":
		return option{"No, and block this host in the future", brainwire.RejectAlways, answer}, true
	}
	return option{}, false
}

// fileApproval is a file change's approval, with the three choices Codex
// offers for one, about the change its item named.
func (d *driver) fileApproval(params json.RawMessage) (brainwire.Question, *question, error) {
	var p struct {
		ItemID string `json:"itemId"`
		Reason string `json:"reason"`
	}
	if json.Unmarshal(params, &p) != nil {
		return brainwire.Question{}, nil, brainwire.ErrNotCarried
	}
	decide := func(d string) any { return map[string]any{"decision": d} }
	about := &brainwire.About{Name: "fileChange", Kind: brainwire.KindEdit, Detail: d.changing[p.ItemID]}
	return permission(words("Would you like to make the following edits?", p.Reason), about, []option{
		{"Yes, proceed", brainwire.AllowOnce, decide("accept")},
		{"Yes, and don't ask again for these files", brainwire.AllowAlways, decide("acceptForSession")},
		{"No, and tell Codex what to do differently", brainwire.RejectOnce, decide("cancel")},
	})
}

// permissionsApproval is a grant of more permissions: those asked for, for
// the turn, the turn under strict review, or the session, or none.
func permissionsApproval(params json.RawMessage) (brainwire.Question, *question, error) {
	var p struct {
		Reason      string                     `json:"reason"`
		Permissions map[string]json.RawMessage `json:"permissions"`
	}
	if json.Unmarshal(params, &p) != nil || p.Permissions == nil {
		return brainwire.Question{}, nil, brainwire.ErrNotCarried
	}
	granted := map[string]json.RawMessage{}
	var asked []string
	for _, name := range []string{"network", "fileSystem"} {
		if v, ok := p.Permissions[name]; ok && string(v) != "null" {
			granted[name] = v
			asked = append(asked, name+": "+string(v))
		}
	}
	grant := func(scope string, strict bool) any {
		answer := map[string]any{"permissions": granted, "scope": scope}
		if strict {
			answer["strictAutoReview"] = true
		}
		return answer
	}
	text := words("Would you like to grant these permissions?", p.Reason)
	if len(asked) > 0 {
		text += "\n" + strings.Join(asked, "\n")
	}
	return permission(text, nil, []option{
		{"Yes, grant these permissions for this turn", brainwire.AllowOnce, grant("turn", false)},
		{"Yes, grant for this turn with strict auto review", brainwire.AllowOnce, grant("turn", true)},
		{"Yes, grant these permissions for this session", brainwire.AllowAlways, grant("session", false)},
		{"No, continue without permissions", brainwire.RejectOnce, map[string]any{"permissions": map[string]any{}, "scope": "turn"}},
	})
}

// elicit is an elicitation's answer: accepted with content and Codex's
// metadata, declined or cancelled.
func elicit(action string, content, meta any) any {
	return map[string]any{"action": action, "content": content, "_meta": meta}
}

// elicitation is an MCP elicitation of the form mode, the one a stable
// client is sent: Codex's own approval of an MCP server's tool, a
// permission, or a server's form. Accept, decline and cancel are its
// documented answers, so either may be declined.
func elicitation(params json.RawMessage) (brainwire.Question, *question, error) {
	var p struct {
		Mode    string          `json:"mode"`
		Message string          `json:"message"`
		Schema  json.RawMessage `json:"requestedSchema"`
		Meta    struct {
			Kind    string          `json:"codex_approval_kind"`
			Persist []string        `json:"persist"`
			Params  json.RawMessage `json:"tool_params"`
		} `json:"_meta"`
		Server string `json:"serverName"`
	}
	if json.Unmarshal(params, &p) != nil || p.Mode != "form" {
		return brainwire.Question{}, nil, brainwire.ErrNotCarried
	}
	if p.Meta.Kind == "mcp_tool_call" {
		return toolApproval(p.Message, p.Server, p.Meta.Persist, p.Meta.Params)
	}
	form, err := formOf(p.Schema)
	if err != nil {
		return brainwire.Question{}, nil, err
	}
	q := brainwire.Question{Kind: brainwire.QuestionForm, Text: p.Message, Decline: true, Form: form}
	return q, &question{form: true, decline: elicit("decline", nil, nil), declineAllowed: true}, nil
}

// toolApproval is Codex's own approval of an MCP server's tool, its choices
// as Codex words them: once, remembered for the session or for good where
// Codex offers that (`persist`), and Cancel.
func toolApproval(message, server string, persist []string, params json.RawMessage) (brainwire.Question, *question, error) {
	options := []option{{"Allow", brainwire.AllowOnce, elicit("accept", map[string]any{}, nil)}}
	if slices.Contains(persist, "session") {
		options = append(options, option{"Allow for this session", brainwire.AllowAlways, elicit("accept", map[string]any{}, map[string]any{"persist": "session"})})
	}
	if slices.Contains(persist, "always") {
		options = append(options, option{"Allow and don't ask me again", brainwire.AllowAlways, elicit("accept", map[string]any{}, map[string]any{"persist": "always"})})
	}
	options = append(options, option{"Cancel", brainwire.RejectOnce, elicit("cancel", nil, nil)})
	about := &brainwire.About{Name: "mcpToolCall", Kind: brainwire.KindOther, Detail: brainwire.InputDetail(params, "", "")}
	q, held, err := permission(message, about, options)
	q.Decline, held.decline, held.declineAllowed = true, elicit("decline", nil, nil), true
	return q, held, err
}

// formOf is an MCP form's requested schema as the wire's form, a field for
// each property in the schema's order: a string, a number, an integer, a
// boolean, a pick of one (`enum` with or without `enumNames`, or `oneOf`)
// or of several (an array of either). Any other is not carried.
func formOf(schema json.RawMessage) (*brainwire.Form, error) {
	var s struct {
		Properties json.RawMessage `json:"properties"`
		Required   []string        `json:"required"`
	}
	if json.Unmarshal(schema, &s) != nil {
		return nil, brainwire.ErrNotCarried
	}
	names, err := keysInOrder(s.Properties)
	if err != nil {
		return nil, brainwire.ErrNotCarried
	}
	var properties map[string]json.RawMessage
	_ = json.Unmarshal(s.Properties, &properties)
	form := &brainwire.Form{}
	for _, name := range names {
		field, ok := fieldOf(name, properties[name])
		if !ok {
			return nil, brainwire.ErrNotCarried
		}
		field.Required = slices.Contains(s.Required, name)
		form.Fields = append(form.Fields, field)
	}
	return form, nil
}

type property struct {
	Type        string    `json:"type"`
	Title       string    `json:"title"`
	Description string    `json:"description"`
	Enum        []string  `json:"enum"`
	EnumNames   []string  `json:"enumNames"`
	OneOf       []titled  `json:"oneOf"`
	AnyOf       []titled  `json:"anyOf"`
	Items       *property `json:"items"`
}

type titled struct {
	Const string `json:"const"`
	Title string `json:"title"`
}

// options are a pick's options, by value and label.
func (p property) options() []brainwire.FieldOption {
	var out []brainwire.FieldOption
	for n, value := range p.Enum {
		label := value
		if n < len(p.EnumNames) {
			label = p.EnumNames[n]
		}
		out = append(out, brainwire.FieldOption{Value: value, Label: label})
	}
	for _, o := range append(p.OneOf, p.AnyOf...) {
		out = append(out, brainwire.FieldOption{Value: o.Const, Label: o.Title})
	}
	return out
}

func fieldOf(name string, raw json.RawMessage) (brainwire.Field, bool) {
	var p property
	if json.Unmarshal(raw, &p) != nil {
		return brainwire.Field{}, false
	}
	f := brainwire.Field{Name: name, Title: p.Title, Description: p.Description}
	if f.Title == "" {
		f.Title = name
	}
	switch {
	case p.Type == "string" && (p.Enum != nil || p.OneOf != nil):
		f.Type, f.Options = "enum", p.options()
	case p.Type == "array" && p.Items != nil && (p.Items.Enum != nil || p.Items.AnyOf != nil || p.Items.OneOf != nil):
		f.Type, f.Options = "enums", p.Items.options()
	case p.Type == "string" || p.Type == "number" || p.Type == "integer" || p.Type == "boolean":
		f.Type = p.Type
	default:
		return brainwire.Field{}, false
	}
	return f, true
}

// keysInOrder are a JSON object's keys as written.
func keysInOrder(object json.RawMessage) ([]string, error) {
	decoder := json.NewDecoder(bytes.NewReader(object))
	if t, err := decoder.Token(); err != nil || t != json.Delim('{') {
		return nil, errors.New("no object")
	}
	var keys []string
	for decoder.More() {
		t, err := decoder.Token()
		if err != nil {
			return nil, err
		}
		var skip json.RawMessage
		if err := decoder.Decode(&skip); err != nil {
			return nil, err
		}
		keys = append(keys, t.(string))
	}
	return keys, nil
}

// reply answers a question with the person's reply, by the answer its
// option, its form or its decline writes: once, then the question is no
// longer the driver's. The form's values go to Codex and nowhere else.
func (d *driver) reply(r brainwire.Reply) error {
	q, ok := d.questions[r.Question]
	if !ok || !d.running() {
		return d.c.Refuse(r.ID, "OpenAI Codex no longer waits on that question.")
	}
	var answer any
	switch n, err := strconv.Atoi(r.Choice); {
	case r.Outcome == brainwire.Chosen && err == nil && n >= 0 && n < len(q.answers) && r.Choice == strconv.Itoa(n):
		answer = q.answers[n]
	case r.Outcome == brainwire.Submitted && q.form && r.Form != nil:
		answer = elicit("accept", r.Form, nil)
	case r.Outcome == brainwire.Declined && q.declineAllowed:
		answer = q.decline
	default:
		return d.c.Refuse(r.ID, "That is no answer the question takes.")
	}
	line, err := brainwire.Marshal(map[string]any{"id": q.request, "result": answer})
	if err != nil {
		return d.c.Refuse(r.ID, "That answer does not read.")
	}
	delete(d.questions, r.Question)
	if err := d.h.Write(line); err != nil {
		return err
	}
	return d.c.Accept(r.ID)
}

// settled says the questions `over` holds for are no longer Codex's to
// wait on: it withdrew or settled them itself, or their turn ended.
func (d *driver) settled(over func(*question) bool) error {
	ids := make([]string, 0, len(d.questions))
	for id := range d.questions {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	for _, id := range ids {
		q := d.questions[id]
		if !over(q) {
			continue
		}
		delete(d.questions, id)
		if err := d.c.Unasked(int64(d.gen), q.work, id); err != nil {
			return err
		}
	}
	return nil
}
