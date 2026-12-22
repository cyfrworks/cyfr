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
	// fields are a form's fields by name.
	fields         []string
	decline        any
	declineAllowed bool
}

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
		// A sub-agent's turn, and a form Codex could tie to no turn (its
		// `turnId` may be null), are the session's turn under way.
		if where.ThreadID != d.session || where.TurnID == "" {
			where.ThreadID, where.TurnID = d.session, d.active
		}
		q.Work = d.workOf(where.TurnID)
		// A question of no work could never be answered.
		if q.Work == "" {
			err = brainwire.ErrNotCarried
		} else {
			err = d.c.Ask(q)
		}
	}
	if errors.Is(err, brainwire.ErrNotCarried) {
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
	}
	// Any other, `item/tool/requestUserInput` among them, which Codex
	// marks experimental, is not carried.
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
	title := titleCommand
	switch {
	case p.Kind == "writeStdin":
		title = titleStdin
	case p.Kind != "" && p.Kind != "command":
		return brainwire.Question{}, nil, brainwire.ErrNotCarried
	case p.Network != nil:
		title = fmt.Sprintf(titleNetwork, p.Network.Host)
	}
	var options []option
	for _, decision := range *raw.Available {
		o, err := commandOption(decision, p.Network != nil)
		if errors.Is(err, errUnoffered) {
			continue
		}
		if err != nil {
			return brainwire.Question{}, nil, err
		}
		options = append(options, o)
	}
	about := &brainwire.About{Name: "commandExecution", Kind: brainwire.KindRun, Detail: brainwire.Detail(p.Command)}
	return permission(words(title, p.Reason), about, options)
}

// errUnoffered is a decision Codex's own approval screen does not offer: a
// rule whose prefix spans lines.
var errUnoffered = errors.New("a decision Codex does not offer")

// commandOption is one of a command's decisions, worded and placed by what
// it is documented to do: once, for the session, a rule kept for later
// commands, a rule for a host, or a refusal that goes on or stops the turn.
// One this driver cannot word faithfully is not carried.
func commandOption(decision json.RawMessage, network bool) (option, error) {
	answer := map[string]any{"decision": decision}
	var plain string
	if json.Unmarshal(decision, &plain) == nil {
		switch plain {
		case "accept":
			if network {
				return option{labelOnce, brainwire.AllowOnce, answer}, nil
			}
			return option{labelProceed, brainwire.AllowOnce, answer}, nil
		case "acceptForSession":
			if network {
				return option{labelHostForNow, brainwire.AllowAlways, answer}, nil
			}
			return option{labelCommandForNow, brainwire.AllowAlways, answer}, nil
		case "decline":
			return option{labelDeclineCommand, brainwire.RejectOnce, answer}, nil
		case "cancel":
			return option{labelCancel, brainwire.RejectOnce, answer}, nil
		}
		return option{}, brainwire.ErrNotCarried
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
		return option{}, brainwire.ErrNotCarried
	}
	switch {
	case amended.Execpolicy != nil && len(amended.Execpolicy.Amendment) > 0:
		prefix, err := commandWords(amended.Execpolicy.Amendment)
		if err != nil {
			return option{}, err
		}
		return option{fmt.Sprintf(labelPrefix, prefix), brainwire.AllowAlways, answer}, nil
	case amended.Network != nil && amended.Network.Amendment.Action == "allow":
		return option{labelHostAllow, brainwire.AllowAlways, answer}, nil
	case amended.Network != nil && amended.Network.Amendment.Action == "deny":
		return option{labelHostBlock, brainwire.RejectAlways, answer}, nil
	}
	return option{}, brainwire.ErrNotCarried
}

// labelFilesDecline is CYFR's words for the app-server's fourth answer to a
// file change, which Codex's terminal does not offer and names no button
// for. Its schema says of it: "User denied the file changes. The agent
// will continue the turn." (`FileChangeApprovalDecision::Decline`, the same
// at 0.167.0 and 0.179.0).
const labelFilesDecline = "Deny and continue"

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
	return permission(words(titleEdits, p.Reason), about, []option{
		{labelProceed, brainwire.AllowOnce, decide("accept")},
		{labelFiles, brainwire.AllowAlways, decide("acceptForSession")},
		{labelFilesDecline, brainwire.RejectOnce, decide("decline")},
		{labelCancel, brainwire.RejectOnce, decide("cancel")},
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
	text := words(titlePermissions, p.Reason)
	if len(asked) > 0 {
		text += "\n" + strings.Join(asked, "\n")
	}
	return permission(text, nil, []option{
		{labelGrantTurn, brainwire.AllowOnce, grant("turn", false)},
		{labelGrantStrict, brainwire.AllowOnce, grant("turn", true)},
		{labelGrantSession, brainwire.AllowAlways, grant("session", false)},
		{labelNoGrant, brainwire.RejectOnce, map[string]any{"permissions": map[string]any{}, "scope": "turn"}},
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
			Persist json.RawMessage `json:"persist"`
			Params  json.RawMessage `json:"tool_params"`
		} `json:"_meta"`
		Server string `json:"serverName"`
	}
	if json.Unmarshal(params, &p) != nil || p.Mode != "form" {
		return brainwire.Question{}, nil, brainwire.ErrNotCarried
	}
	if p.Meta.Kind == "mcp_tool_call" {
		persist, ok := persisted(p.Meta.Persist)
		if !ok {
			return brainwire.Question{}, nil, brainwire.ErrNotCarried
		}
		return toolApproval(p.Message, p.Server, persist, p.Meta.Params)
	}
	form, err := formOf(p.Schema)
	if err != nil {
		return brainwire.Question{}, nil, err
	}
	q := brainwire.Question{Kind: brainwire.QuestionForm, Text: p.Message, Decline: true, Form: form}
	held := &question{form: true, decline: elicit("decline", nil, nil), declineAllowed: true}
	for _, f := range form.Fields {
		held.fields = append(held.fields, f.Name)
	}
	return q, held, nil
}

// persisted are the lasting choices an MCP tool's approval offers, as Codex
// writes them: a list, or one string for a single choice, or none.
func persisted(raw json.RawMessage) ([]string, bool) {
	var one string
	var many []string
	switch {
	case len(raw) == 0 || string(raw) == "null":
		return nil, true
	case json.Unmarshal(raw, &one) == nil:
		return []string{one}, true
	case json.Unmarshal(raw, &many) == nil:
		return many, true
	}
	return nil, false
}

// toolApproval is Codex's own approval of an MCP server's tool, its choices
// as Codex words them: once, remembered for the session or for good where
// Codex offers that (`persist`), and Cancel.
func toolApproval(message, server string, persist []string, params json.RawMessage) (brainwire.Question, *question, error) {
	options := []option{{labelAllow, brainwire.AllowOnce, elicit("accept", map[string]any{}, nil)}}
	if slices.Contains(persist, "session") {
		options = append(options, option{labelAllowSession, brainwire.AllowAlways, elicit("accept", map[string]any{}, map[string]any{"persist": "session"})})
	}
	if slices.Contains(persist, "always") {
		options = append(options, option{labelAllowAlways, brainwire.AllowAlways, elicit("accept", map[string]any{}, map[string]any{"persist": "always"})})
	}
	options = append(options, option{labelToolCancel, brainwire.RejectOnce, elicit("cancel", nil, nil)})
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
	// The limits a program may set on a field (MCP's, as Codex's schema
	// types them): a text's length and format, a number's least and most,
	// a multi-pick's count.
	MinLength   *int64    `json:"minLength"`
	MaxLength   *int64    `json:"maxLength"`
	Format      string    `json:"format"`
	Minimum     *float64  `json:"minimum"`
	Maximum     *float64  `json:"maximum"`
	MinItems    *int64    `json:"minItems"`
	MaxItems    *int64    `json:"maxItems"`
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
	// Each limit goes on as the wire's own member for it; one the wire does
	// not take beside the field's type, a format it does not name, or a
	// least above a most is not carried (Ask), and a member Codex does not
	// document, which may hold a limit, neither (documented).
	var p property
	if !documented(raw) || json.Unmarshal(raw, &p) != nil {
		return brainwire.Field{}, false
	}
	f := brainwire.Field{Name: name, Title: p.Title, Description: p.Description, Format: p.Format,
		MinLength: p.MinLength, MaxLength: p.MaxLength, Minimum: p.Minimum, Maximum: p.Maximum,
		MinItems: p.MinItems, MaxItems: p.MaxItems}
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

// schemaKeys are the members Codex's form schema documents for a field
// (`McpElicitation*Schema`, the same at 0.167.0 and 0.179.0).
var schemaKeys = []string{"type", "title", "description", "default", "enum", "enumNames", "oneOf", "anyOf", "items",
	"minLength", "maxLength", "format", "minimum", "maximum", "minItems", "maxItems"}

// documented says whether a field's schema holds only the members Codex
// documents, its items' among them.
func documented(raw json.RawMessage) bool {
	var p map[string]json.RawMessage
	if json.Unmarshal(raw, &p) != nil {
		return false
	}
	for key := range p {
		if !slices.Contains(schemaKeys, key) {
			return false
		}
	}
	items, ok := p["items"]
	return !ok || documented(items)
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

// fits says whether a form's values are of its own fields, none of them
// null: the holder holds each to its field, and what it was not given to
// hold reaches no program.
func (q *question) fits(values map[string]json.RawMessage) bool {
	for name, value := range values {
		if !slices.Contains(q.fields, name) || string(bytes.TrimSpace(value)) == "null" {
			return false
		}
	}
	return true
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
	case r.Outcome == brainwire.Submitted && q.form && r.Form != nil && q.fits(r.Form):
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

// commandWords is a command as Codex's own approval screen writes it, as
// its terminal renders an amendment's prefix (`strip_bash_lc_and_escape`,
// tui/src/exec_command.rs, the same at 0.167.0 and 0.179.0): a script run
// by bash, zsh or sh with `-c` or `-lc` is the script itself, and any other
// command is its words joined as the `shlex` crate 1.3.0 quotes them. One
// whose rendering spans lines Codex does not offer, and a PowerShell
// command or a word with a NUL, whose rendering this driver does not
// share, cannot be shown faithfully.
func commandWords(command []string) (string, error) {
	var words string
	if len(command) == 3 && (command[1] == "-c" || command[1] == "-lc") {
		switch shellName(command[0]) {
		case "bash", "zsh", "sh":
			words = command[2]
		}
	}
	if words == "" {
		if len(command) > 0 && (shellName(command[0]) == "pwsh" || shellName(command[0]) == "powershell") {
			return "", brainwire.ErrNotCarried
		}
		quoted := make([]string, len(command))
		for n, word := range command {
			if strings.ContainsRune(word, 0) {
				return "", brainwire.ErrNotCarried
			}
			quoted[n] = shellQuote(word)
		}
		words = strings.Join(quoted, " ")
	}
	if strings.ContainsAny(words, "\n\r") {
		return "", errUnoffered
	}
	return words, nil
}

// shellName is a shell's name as Codex detects one: its path whole, or its
// last part without its extension.
func shellName(path string) string {
	switch path {
	case "zsh", "sh", "cmd", "bash", "pwsh", "powershell":
		return path
	}
	base := path[strings.LastIndex(path, "/")+1:]
	if dot := strings.LastIndex(base, "."); dot > 0 {
		base = base[:dot]
	}
	if base == path {
		return ""
	}
	return shellName(base)
}

// shellQuote quotes one word as shlex 1.3.0 does: whole runs of it as they
// are, in single quotes or in double quotes, the first that fits each.
func shellQuote(word string) string {
	if word == "" {
		return "''"
	}
	var out strings.Builder
	rest := []byte(word)
	for len(rest) > 0 {
		n, how := quoting(rest)
		chunk := rest[:n]
		rest = rest[n:]
		if how == 'u' && out.Len() == 0 && len(rest) == 0 {
			return word
		}
		switch how {
		case 'u':
			out.Write(chunk)
		case 's':
			out.WriteByte('\'')
			out.Write(chunk)
			out.WriteByte('\'')
		default:
			out.WriteByte('"')
			for _, c := range chunk {
				if c == '$' || c == '`' || c == '"' || c == '\\' {
					out.WriteByte('\\')
				}
				out.WriteByte(c)
			}
			out.WriteByte('"')
		}
	}
	return out.String()
}

// quoting is the length of the longest prefix of `b` one way of quoting
// takes, and that way: 'u' unquoted, 's' single, 'd' double quotes.
func quoting(b []byte) (int, byte) {
	const unquoted, single, double = 1, 2, 4
	ok := unquoted | single | double
	i := 0
	if b[0] == '^' {
		ok, i = single, 1
	}
	for ; i < len(b); i++ {
		c, now := b[i], ok
		if c >= 0x80 || !bareOK(c) {
			now &^= unquoted
		}
		if c < 0x80 && (c == '\'' || c == '^' || c == '\\') {
			now &^= single
		}
		if c < 0x80 && (c == '`' || c == '$' || c == '!' || c == '^') {
			now &^= double
		}
		if now == 0 {
			break
		}
		ok = now
	}
	switch {
	case ok&unquoted != 0:
		return i, 'u'
	case ok&single != 0:
		return i, 's'
	}
	return i, 'd'
}

// bareOK says whether an ASCII byte is written unquoted.
func bareOK(c byte) bool {
	return c >= '0' && c <= '9' || c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || strings.IndexByte("+-./:@]_", c) >= 0
}
