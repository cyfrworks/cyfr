// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"fmt"
	"slices"
	"strconv"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// The Agent Client Protocol, version 1, as the driver speaks it on the
// program's standard input and output: JSON-RPC 2.0, one message a line.
// The driver sends `initialize`, `session/new`, `session/resume`,
// `session/load`, `session/list`, `session/set_config_option`,
// `session/prompt`, `session/close` and `session/delete`, each optional one
// only where the program advertises it, and the `session/cancel`
// notification. What the program asks the person (asksPerson) it carries to
// the person and back (question.go), and it answers any other request of the
// program's with method-not-found (-32601). It reads `session/update` notifications, and
// drops each kind it does not use.

const protocolVersion = 1

func request(id int, method string, params any) []byte {
	line, _ := brainwire.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
	return line
}

func notification(method string, params any) []byte {
	line, _ := brainwire.Marshal(map[string]any{"jsonrpc": "2.0", "method": method, "params": params})
	return line
}

func answerLine(id json.RawMessage, result any) []byte {
	line, _ := brainwire.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "result": result})
	return line
}

func errorLine(id json.RawMessage, code int, message string) []byte {
	line, _ := brainwire.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "error": map[string]any{"code": code, "message": message}})
	return line
}

func refuseLine(id json.RawMessage, method string) []byte {
	line, _ := brainwire.Marshal(map[string]any{"jsonrpc": "2.0", "id": id,
		"error": map[string]any{"code": -32601, "message": "CYFR does not answer " + method}})
	return line
}

// asksPerson says a request of the program's is a question to the person: a
// permission or a form (ACP's `session/request_permission` and
// `elicitation/create`), carried to the person in a turn (question.go).
func asksPerson(method string) bool {
	return method == "session/request_permission" || method == "elicitation/create"
}

// cancelledLine answers a question of the program's as one nobody answered,
// the answer ACP requires of a client that cancelled the turn asking it.
func cancelledLine(m rpc) []byte {
	if m.Method == "elicitation/create" {
		return answerLine(m.ID, map[string]any{"action": "cancel"})
	}
	return answerLine(m.ID, map[string]any{"outcome": map[string]any{"outcome": "cancelled"}})
}

// initializeParams advertise no file system and no terminal, since the
// program uses its own tools in its own folder, and forms, the elicitation
// mode the person answers in the thread; never one that opens an address.
func initializeParams() map[string]any {
	return map[string]any{
		"protocolVersion": protocolVersion,
		"clientCapabilities": map[string]any{
			"fs":          map[string]any{"readTextFile": false, "writeTextFile": false},
			"terminal":    false,
			"elicitation": map[string]any{"form": map[string]any{}},
		},
		"clientInfo": map[string]any{"name": "cyfr", "title": "CYFR", "version": "1"},
	}
}

// ACP's error codes the driver reads (its error page), and JSON-RPC's own.
const (
	codeInvalidRequest = -32600
	codeNoMethod       = -32601
	codeInvalidParams  = -32602
	codeSignIn         = -32000
	codeNotFound       = -32002
	// codeRequestCancelled answers a request its sender cancelled
	// (`$/cancel_request`).
	codeRequestCancelled = -32800
)

type rpcError struct {
	Code    int             `json:"code"`
	Message string          `json:"message"`
	Data    json.RawMessage `json:"data"`
}

// rpc is one line of the program's, as far as the driver reads it: an
// answer to a request of the driver's (an id, no method), a request of the
// program's (an id and a method) or a notification (a method alone).
type rpc struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
	Result json.RawMessage `json:"result"`
	Error  *rpcError       `json:"error"`
}

// idKey is a JSON-RPC id as the driver keys its requests: a number's
// digits, or a string's content.
func idKey(raw json.RawMessage) string {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return s
	}
	return string(raw)
}

// initialized is what the driver reads of initialize's answer.
type initialized struct {
	ProtocolVersion json.RawMessage `json:"protocolVersion"`
	Capabilities    json.RawMessage `json:"agentCapabilities"`
}

// agentCapabilities are the optional parts of ACP the program advertises,
// each there and not null, or not to be used.
type agentCapabilities struct {
	LoadSession bool `json:"loadSession"`
	Prompt      struct {
		Image           bool `json:"image"`
		EmbeddedContext bool `json:"embeddedContext"`
	} `json:"promptCapabilities"`
	Session struct {
		Resume       json.RawMessage `json:"resume"`
		List         json.RawMessage `json:"list"`
		Close        json.RawMessage `json:"close"`
		Delete       json.RawMessage `json:"delete"`
		SystemPrompt json.RawMessage `json:"systemPrompt"`
	} `json:"sessionCapabilities"`
	// Auth.Status is there for a program that answers `auth/status`.
	Auth struct {
		Status json.RawMessage `json:"status"`
	} `json:"auth"`
}

func offered(capability json.RawMessage) bool {
	return len(capability) > 0 && string(capability) != "null"
}

// disposable says the program deletes a session and lists those it has, so
// that a session of the driver's own can be made and shown gone.
func (c agentCapabilities) disposable() bool {
	return offered(c.Session.Delete) && offered(c.Session.List)
}

// qualify is why the program's initialize answer does not qualify it, with
// what the person reads of it, or "": protocol 1, and a way to go on with a
// session. The words are the driver's, for its standard error; only the
// code reaches the wire. The program's version is read and held to its
// floor before the driver first runs it (brainwire.Program).
func qualify(p *profile, answer initialized, caps agentCapabilities) (brainwire.Why, string) {
	switch {
	case string(answer.ProtocolVersion) != strconv.Itoa(protocolVersion):
		return brainwire.WhyUnsupported, fmt.Sprintf("%s answered ACP protocol version %s, not %d, the one CYFR speaks", p.title, answer.ProtocolVersion, protocolVersion)
	case !caps.LoadSession && !offered(caps.Session.Resume):
		return brainwire.WhyUnsupported, fmt.Sprintf("%s offers neither to resume nor to load a session, one of which CYFR needs to go on with one", p.title)
	}
	return brainwire.Why{}, ""
}

// notFound says the error is ACP's resource-not-found, and what it names in
// its `data.sessionId`, the one place ACP has for the session missing: ""
// for none, since what is missing may be a file. Its message is words for a
// person, and is not read.
func (e *rpcError) notFound() (is bool, session string) {
	var data struct {
		Session string `json:"sessionId"`
	}
	_ = json.Unmarshal(e.Data, &data)
	return e.Code == codeNotFound, data.Session
}

// configOption is one of a session's config options, its choices flat.
type configOption struct {
	ID       string `json:"id"`
	Category string `json:"category"`
	Current  string `json:"currentValue"`
	Options  []struct {
		Value   string `json:"value"`
		Name    string `json:"name"`
		Options []struct {
			Value string `json:"value"`
			Name  string `json:"name"`
		} `json:"options"`
	} `json:"options"`
}

type choice struct{ value, name string }

// choices are the option's values, a group's flattened in place.
func (o *configOption) choices() []choice {
	var out []choice
	for _, entry := range o.Options {
		if entry.Value != "" {
			out = append(out, choice{entry.Value, entry.Name})
		}
		for _, grouped := range entry.Options {
			out = append(out, choice{grouped.Value, grouped.Name})
		}
	}
	return out
}

// sessionAnswer is what the driver reads of a session/new, resume or load
// answer, and of an option's: the session and its config options.
type sessionAnswer struct {
	SessionID string         `json:"sessionId"`
	Options   []configOption `json:"configOptions"`
}

// changedOptions are a session's config options as a session/update tells of
// their change, all of them, or nil for an update of anything else.
func changedOptions(update json.RawMessage) []configOption {
	var changed struct {
		Update  string         `json:"sessionUpdate"`
		Options []configOption `json:"configOptions"`
	}
	if json.Unmarshal(update, &changed) != nil || changed.Update != "config_option_update" {
		return nil
	}
	return changed.Options
}

// option is the session's config option of `category`, or nil.
func option(options []configOption, category string) *configOption {
	for i := range options {
		if options[i].Category == category {
			return &options[i]
		}
	}
	return nil
}

// offers says the value is one the option lists, the only ones a client may
// ask for.
func (o *configOption) offers(value string) bool {
	return slices.ContainsFunc(o.choices(), func(c choice) bool { return c.value == value })
}

// current is the value the session's option of `category` has, or "".
func current(options []configOption, category string) string {
	if o := option(options, category); o != nil {
		return o.Current
	}
	return ""
}

// listedModels are the models the session's `model` option offers, each
// with the efforts `efforts` names for it.
func listedModels(options []configOption, efforts map[string][]string) []brainwire.Model {
	models := []brainwire.Model{}
	if model := option(options, "model"); model != nil {
		for _, c := range model.choices() {
			models = brainwire.AppendModel(models, c.value, c.name, append([]string{}, efforts[c.value]...))
		}
	}
	return models
}

// unsetEffort is the value of an effort option that names no effort of its
// own, which is never listed as one.
const unsetEffort = "default"

// selectedEfforts are the efforts a `thought_level` option of options
// offers for the model the session has now.
func selectedEfforts(options []configOption) []string {
	out := []string{}
	if o := option(options, "thought_level"); o != nil {
		for _, c := range o.choices() {
			if c.value != unsetEffort {
				out = append(out, c.value)
			}
		}
	}
	return out
}

// promptContent is a post's blocks as an ACP prompt's content: text; an
// image where the program takes one; a document as an embedded resource
// where it takes one; and in place of any other block, one line of text
// naming the file's type, so the post is written with the rest.
func promptContent(blocks []brainwire.Block, caps agentCapabilities, title string) []any {
	out := make([]any, 0, len(blocks))
	for i, b := range blocks {
		switch {
		case b.Type == "text":
			out = append(out, textBlock(b.Text))
		case b.Type == "image" && caps.Prompt.Image:
			out = append(out, map[string]any{"type": "image", "mimeType": b.MediaType, "data": b.Data})
		case b.Type == "document" && caps.Prompt.EmbeddedContext:
			out = append(out, map[string]any{"type": "resource", "resource": map[string]any{
				"uri": fmt.Sprintf("cyfr://attachment/%d", i+1), "mimeType": b.MediaType, "blob": b.Data}})
		default:
			out = append(out, textBlock(fmt.Sprintf("A file of type %s was attached; %s does not take it, so it is not handed over.", b.MediaType, title)))
		}
	}
	return out
}

func textBlock(text string) map[string]any { return map[string]any{"type": "text", "text": text} }

// promptUsage reads a prompt answer's usage under the session's model, each
// of the wire's counts the sum of the profile's names for it. No usage is
// "unavailable", never zeros. ACP leaves out a count its program does not
// report, and one required count, `totalTokens`, is all of them: a count
// left out is zero only where those given make the whole of it, and a total
// they do not make is "partial", naming no model's counts, as is a model
// the wire cannot name.
func promptUsage(raw json.RawMessage, model string, p *profile) (string, []brainwire.ModelCounts) {
	var usage map[string]json.RawMessage
	if len(raw) == 0 || json.Unmarshal(raw, &usage) != nil || usage == nil {
		return "unavailable", nil
	}
	read := func(field string) (uint64, bool) {
		var n uint64
		return n, brainwire.IsCount(usage[field]) && json.Unmarshal(usage[field], &n) == nil
	}
	total, ok := read("totalTokens")
	counts := map[string]uint64{}
	for name, fields := range p.counts {
		counts[name] = 0
		for _, field := range fields {
			if value := usage[field]; len(value) == 0 || string(value) == "null" {
				continue
			}
			n, reads := read(field)
			ok = ok && reads && n <= total
			counts[name] += n
		}
		if ok = ok && counts[name] <= total; ok {
			total -= counts[name]
		}
	}
	if !ok || total != 0 || !brainwire.IsID(model) {
		return "partial", []brainwire.ModelCounts{}
	}
	return "partial", []brainwire.ModelCounts{{Model: model, Counts: counts}}
}

// less is a usage without the counts of `told`, an earlier one of the same
// prompt's.
func less(usage, told json.RawMessage) json.RawMessage {
	var all, before map[string]uint64
	if len(told) == 0 || json.Unmarshal(usage, &all) != nil || json.Unmarshal(told, &before) != nil {
		return usage
	}
	for name, n := range before {
		all[name] -= min(n, all[name])
	}
	rest, _ := json.Marshal(all)
	return rest
}

// failed is the wire's type for a request's error and, in Unix seconds, when
// the limit it reports lifts, 0 where it names no time: read from ACP's own
// sign-in code and what the profile reads of the error's code and typed
// `data`, never from its words.
func failed(p *profile, e *rpcError, now time.Time) (string, int64) {
	if e.Code == codeSignIn {
		return "authentication", 0
	}
	if p.failure != nil {
		if kind, resets := p.failure(e, now); kind != "" {
			return kind, resets
		}
	}
	return "provider_error", 0
}

// errorSentence is the driver's one-line kind of an error of the
// program's, which the program's own words follow (brainwire.Reason).
func errorSentence(p *profile, e *rpcError, now time.Time) string {
	kind, resets := failed(p, e, now)
	return kindSentence(p, kind, resets)
}

func kindSentence(p *profile, kind string, resets int64) string {
	words := p.title + " reported an error of its provider"
	switch kind {
	case "authentication":
		words = p.title + "'s sign-in was refused; sign it in again with Sign in on the Programs page"
		if p.refusedSentence != "" {
			words = p.refusedSentence
		}
	case "rate_limited":
		words = p.title + " reported a rate limit"
	case "usage_limited":
		words = p.title + " reported that a usage limit is used up"
	case "overloaded":
		words = p.title + " reported its model service overloaded"
	case "timed_out":
		words = p.title + " reported that its provider did not answer in time"
	case "invalid_request":
		words = p.title + " refused to go on with the request"
	}
	if resets > 0 {
		words += "; " + brainwire.UntilWords(resets)
	}
	return words
}

// strayStopSentence says a turn ended for a reason ACP does not name.
func strayStopSentence(p *profile) string {
	return p.title + " ended its turn in a way CYFR did not ask for."
}
