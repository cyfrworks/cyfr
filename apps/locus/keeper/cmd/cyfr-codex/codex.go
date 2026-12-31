// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// Codex's app-server protocol on its standard input and output, as the
// driver speaks it: JSON-RPC 2.0 messages without the `jsonrpc` member, one
// per line. Every request the driver sends is one its schema holds as
// stable (0.167.0 to 0.179.0), so `initialize` opts into no experimental
// API. Of Codex's own requests, one that asks the person something is
// their question (asksThePerson, questions.go), and the rest are refused.

// appServer is the harness's command line's own argument.
const appServer = "app-server"

// originator is the driver's name to Codex, which records it as the
// `originator` of each thread it starts.
const originator = "cyfr"

// threadPolicy is how a thread runs: Codex's own sandbox and approval
// policy, given on `thread/start` and `thread/resume`.
type threadPolicy struct{ sandbox, approvalPolicy string }

// accessChoices are the access choices the driver lists, each with the
// policy a thread starts and resumes under in it; a start naming none runs
// in the first. Full access is the keeper's box as the only boundary (the
// user's ruling D2): Codex's own sandbox is off, since it would nest a
// second sandbox inside the box's and its namespaces are not the box's to
// grant, and it asks for nothing: its commands and patches run as the box
// lets them, and are shown by name with what each runs or changes
// (detail), never with their output.
var accessChoices = []brainwire.Access[threadPolicy]{
	{Choice: brainwire.Choice{ID: "full-access", Name: "Full access, no approvals"},
		Native: threadPolicy{sandbox: "danger-full-access", approvalPolicy: "never"}},
}

// subAgentCall is the type of a thread's item that starts a sub-agent, a
// thread of its own, or speaks to one.
const subAgentCall = "collabAgentToolCall"

// subAgentActivity is the type of the item by which newer models' threads
// say the same (0.167.0 to 0.179.0): one item for a sub-agent's start and
// one more for each thing it comes to, of which the first alone is shown.
const subAgentActivity = "subAgentActivity"

// ownTools are the types of Codex's thread items that are its own tools,
// shown as `own` by that name.
var ownTools = map[string]bool{
	"commandExecution": true, "fileChange": true, "mcpToolCall": true, "webSearch": true,
	"imageView": true, "imageGeneration": true, subAgentCall: true, subAgentActivity: true,
}

// ownKinds are the wire's kinds of Codex's own tools, by item type
// (`own.kind`); any other is other.
var ownKinds = map[string]string{"commandExecution": brainwire.KindRun, "fileChange": brainwire.KindEdit,
	"webSearch": brainwire.KindFetch, "imageView": brainwire.KindRead}

// ownKind is what a run of the item type `t` does as the wire names it.
func ownKind(t string) string {
	if kind, ok := ownKinds[t]; ok {
		return kind
	}
	return brainwire.KindOther
}

// mediaTypes are the images Codex takes as input (by data URL); it takes no
// document.
var mediaTypes = map[string]bool{"image/jpeg": true, "image/png": true, "image/gif": true, "image/webp": true}

func request(id, method string, params any) []byte {
	line, _ := brainwire.Marshal(map[string]any{"id": id, "method": method, "params": params})
	return line
}

func initializeLine(id string) []byte {
	return request(id, "initialize", map[string]any{
		"clientInfo": map[string]any{"name": originator, "title": "CYFR", "version": "1"},
	})
}

func initializedLine() []byte {
	line, _ := brainwire.Marshal(map[string]any{"method": "initialized"})
	return line
}

// threadStart starts a new thread under its access's policy, with CYFR's
// system prompt as developer instructions beside Codex's own, the start's
// model, and CYFR's tools as the MCP server `server` of this thread's own
// configuration (toolServer), or none when it is nil.
func threadStart(id, system string, server map[string]any, config brainwire.Config, policy threadPolicy, keys []keyrelay.Key) []byte {
	return request(id, "thread/start", threadParams(system, server, config, policy, keys))
}

// threadResume resumes the thread the folder holds, under its access's
// policy and with this start's tools, whatever it was started with.
func threadResume(id, thread, system string, server map[string]any, config brainwire.Config, policy threadPolicy, keys []keyrelay.Key) []byte {
	params := threadParams(system, server, config, policy, keys)
	params["threadId"], params["excludeTurns"] = thread, true
	return request(id, "thread/resume", params)
}

// A thread asks OpenAI at the driver where the person gave the program a key
// for it (`keys`), by Codex's own setting for where its own provider is: the
// thread stays that provider's, which Codex lets no later start change, so one
// goes on with the key and without. Codex sends no token there but a sign-in's,
// so the address names the driver's; a sign-in it keeps is not used, and what
// it sends of that goes no further than the driver. A body Codex writes for a
// sign-in it compresses, which the provider reads from a key's holder plain.
func threadParams(system string, server map[string]any, config brainwire.Config, policy threadPolicy, keys []keyrelay.Key) map[string]any {
	params := map[string]any{"approvalPolicy": policy.approvalPolicy, "sandbox": policy.sandbox}
	if system != "" {
		params["developerInstructions"] = system
	}
	if config.Model != "" {
		params["model"] = config.Model
	}
	own := map[string]any{}
	if server != nil {
		own["mcp_servers"] = server
	}
	for _, k := range keys {
		own["openai_base_url"] = k.At()
		own["features"] = map[string]any{"enable_request_compression": false}
	}
	if len(own) > 0 {
		params["config"] = own
	}
	return params
}

// turnStart starts a turn of `input` under the post's uuid, with the
// start's effort, which Codex takes per turn.
func turnStart(id, thread string, input []any, uuid string, config brainwire.Config) []byte {
	params := map[string]any{"threadId": thread, "input": input, "clientUserMessageId": uuid}
	if config.Effort != "" {
		params["effort"] = config.Effort
	}
	return request(id, "turn/start", params)
}

// turnSteer adds `input` to the turn `turn` while it is under way, under the
// post's uuid; Codex refuses it once that turn is not (-32600, "no active
// turn to steer") and opens no turn.
func turnSteer(id, thread, turn string, input []any, uuid string) []byte {
	return request(id, "turn/steer", map[string]any{"threadId": thread, "expectedTurnId": turn, "input": input, "clientUserMessageId": uuid})
}

// inputItems are a post's blocks as Codex's input items. Codex takes text
// and images: a block of any other kind, a PDF's among them, becomes one
// line of text in its place that says a file of its type was attached, so
// the post is written with the rest.
func inputItems(blocks []brainwire.Block) []any {
	out := make([]any, 0, len(blocks))
	for _, b := range blocks {
		switch {
		case b.Type == "text":
			out = append(out, textItem(b.Text))
		case b.Type == "image" && mediaTypes[b.MediaType]:
			out = append(out, map[string]any{"type": "image", "url": "data:" + b.MediaType + ";base64," + b.Data})
		default:
			out = append(out, textItem(fmt.Sprintf("A file of type %s was attached; OpenAI Codex takes text and images, so it is not handed over.", b.MediaType)))
		}
	}
	return out
}

func textItem(text string) map[string]any {
	return map[string]any{"type": "text", "text": text, "text_elements": []any{}}
}

// refuseLine refuses a request of Codex's the driver does not answer.
func refuseLine(id json.RawMessage, method string) []byte {
	line, _ := brainwire.Marshal(map[string]any{"id": id, "error": map[string]any{"code": -32601, "message": "CYFR does not answer " + method}})
	return line
}

// unasked are the requests of Codex's that put nothing to the person, each
// refused: a call of a tool only an older driver's thread was given, a
// clock, an attestation and a token CYFR has none of.
var unasked = map[string]bool{
	"item/tool/call": true, "currentTime/read": true, "attestation/generate": true, "account/chatgptAuthTokens/refresh": true,
}

// asksThePerson says whether a request of Codex's puts something to the
// person, a permission, a form or a choice: every method the driver does
// not know as another, so a new one is never answered for them.
func asksThePerson(method string) bool { return !unasked[method] }

// rpc is one line of Codex's, as far as the driver reads it: a response to
// a request of the driver's (an id, no method), a request of Codex's (an
// id and a method) or a notification (a method alone).
type rpc struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
	Result json.RawMessage `json:"result"`
	Error  *refusal        `json:"error"`
}

// invalidRequest is the code Codex refuses a request with before it acts
// on it (0.167.0 to 0.179.0: a steer of no active turn, a thread it does
// not hold, a removal of one another process has open). Any other code is
// a failure of its own, which may have come part way.
const invalidRequest = -32600

// item is a thread item, as far as the driver reads one: an own tool's as
// far as its detail says what it runs or changed.
type item struct {
	Type      string          `json:"type"`
	ID        string          `json:"id"`
	ClientID  string          `json:"clientId"`
	Text      string          `json:"text"`
	Command   string          `json:"command"`
	Query     string          `json:"query"`
	Server    string          `json:"server"`
	Tool      string          `json:"tool"`
	Kind      json.RawMessage `json:"kind"`
	Arguments json.RawMessage `json:"arguments"`
	Changes   []struct {
		Path string `json:"path"`
		Diff string `json:"diff"`
	} `json:"changes"`
}

// started is what an own tool's start says it does: a command's command
// line, else what it acts on (a search's query, the paths a patch
// changes), else a server's call's arguments.
func (i item) started() string {
	switch {
	case i.Command != "":
		return brainwire.Detail(i.Command)
	case i.Query != "":
		return brainwire.Detail(i.Query)
	case len(i.Changes) > 0:
		paths := make([]string, len(i.Changes))
		for n, c := range i.Changes {
			paths[n] = c.Path
		}
		return brainwire.Detail(strings.Join(paths, "\n"))
	}
	return brainwire.InputDetail(i.Arguments, "", "")
}

// ended is what an own tool's end says it did: a patch's change of each
// path, as Codex's diff of it.
func (i item) ended() string {
	var b strings.Builder
	for n, c := range i.Changes {
		if n > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(c.Path + "\n" + c.Diff)
		if b.Len() > brainwire.MaxDetailBytes {
			break
		}
	}
	return brainwire.Detail(b.String())
}

// notice is a notification's parameters, as far as the driver reads them.
type notice struct {
	ThreadID   string          `json:"threadId"`
	TurnID     string          `json:"turnId"`
	ItemID     string          `json:"itemId"`
	Delta      string          `json:"delta"`
	Item       item            `json:"item"`
	ToModel    string          `json:"toModel"`
	TokenUsage json.RawMessage `json:"tokenUsage"`
	Turn       struct {
		ID     string          `json:"id"`
		Status string          `json:"status"`
		Error  json.RawMessage `json:"error"`
	} `json:"turn"`
}

// codexCounts are the wire's counts by the names Codex gives them in a
// thread's token usage (`TokenUsageBreakdown`): input with cached input
// among it, as the Responses API counts it, output with reasoning among
// it, cached input, and cache writes. Its reasoning output and its total
// are inside those, so neither is counted again.
var codexCounts = map[string]string{
	"input_tokens":       "inputTokens",
	"output_tokens":      "outputTokens",
	"cache_read_tokens":  "cachedInputTokens",
	"cache_write_tokens": "cacheWriteInputTokens",
}

// threadTotal reads a `thread/tokenUsage/updated`'s `tokenUsage` as the
// wire carries a total: the thread's counts so far, across every model it
// ran, as one entry under the model the thread runs now. Its `last` is not
// read: Codex sends a total again unchanged whenever its rate limits
// update, so counting each `last` would count a call twice. No total is
// "unavailable", never zeros; a total one of whose counts does not read is
// "partial", naming no model's counts, since a thread has one entry.
func threadTotal(raw json.RawMessage, model string) (string, []brainwire.ModelCounts) {
	var usage struct {
		Total map[string]json.RawMessage `json:"total"`
	}
	if json.Unmarshal(raw, &usage) != nil || usage.Total == nil {
		return "unavailable", nil
	}
	counts := map[string]uint64{}
	names := make([]string, 0, len(codexCounts))
	for name := range codexCounts {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		var n uint64
		value := usage.Total[codexCounts[name]]
		if !brainwire.IsCount(value) || json.Unmarshal(value, &n) != nil {
			return "partial", []brainwire.ModelCounts{}
		}
		counts[name] = n
	}
	if !brainwire.IsID(model) {
		return "partial", []brainwire.ModelCounts{}
	}
	return "complete", []brainwire.ModelCounts{{Model: model, Counts: counts}}
}

// errorKind is the wire's error type for the error a turn failed with, by
// its `codexErrorInfo`: the account's, the provider's, the request's or
// the model's.
func errorKind(raw json.RawMessage) string {
	var e struct {
		Info json.RawMessage `json:"codexErrorInfo"`
	}
	_ = json.Unmarshal(raw, &e)
	var plain string
	status := uint64(0)
	if json.Unmarshal(e.Info, &plain) != nil {
		// A variant carrying an HTTP status is `{variant: {httpStatusCode}}`.
		var variant map[string]struct {
			Status uint64 `json:"httpStatusCode"`
		}
		_ = json.Unmarshal(e.Info, &variant)
		for _, v := range variant {
			status = v.Status
		}
	}
	switch {
	case plain == "unauthorized" || status == 401 || status == 403:
		return "authentication"
	case usageLimits[plain]:
		return "usage_limited"
	case plain == "rateLimitExceeded" || status == 429:
		return "rate_limited"
	case status == 408 || status == 504:
		return "timed_out"
	case plain == "serverOverloaded" || status == 503 || status == 529:
		return "overloaded"
	case plain == "badRequest" || plain == "contextWindowExceeded":
		return "invalid_request"
	case plain == "modelNotFound":
		return "unknown_model"
	}
	return "provider_error"
}

// usageLimits are the infos of a plan's, a credit's or a spending limit
// used up (0.179.0; 0.167.0 has the first two).
var usageLimits = map[string]bool{
	"usageLimitExceeded": true, "sessionBudgetExceeded": true, "apiKeySpendLimitExceeded": true, "projectSpendLimitExceeded": true,
	"organizationSpendLimitExceeded": true, "gatewaySpendLimitExceeded": true,
}

// turnSentence is the driver's kind for the error a turn failed with
// (errorSentence), a limit's with when it lifts when Codex named the reset
// of one it reached (reachedReset), 0 for none.
func turnSentence(kind string, resets int64) string {
	said := errorSentence(kind)
	if resets > 0 && (kind == "usage_limited" || kind == "rate_limited") {
		return said + "; " + brainwire.UntilWords(resets)
	}
	return said
}

// reachedReset is when the limits Codex reports reached all lift, by its
// `account/rateLimits/updated` (0.169.0: `rateLimits` with a `primary` and
// a `secondary` window, each null or its `usedPercent` and `resetsAt`, in
// Unix seconds): the latest reset of a window used to 100 percent or past
// it, or 0 when none is or it does not read.
func reachedReset(params json.RawMessage) int64 {
	type window struct {
		Used   float64 `json:"usedPercent"`
		Resets int64   `json:"resetsAt"`
	}
	var notice struct {
		Limits struct {
			Primary   *window `json:"primary"`
			Secondary *window `json:"secondary"`
		} `json:"rateLimits"`
	}
	if json.Unmarshal(params, &notice) != nil {
		return 0
	}
	var latest int64
	for _, w := range []*window{notice.Limits.Primary, notice.Limits.Secondary} {
		if w != nil && w.Used >= 100 && w.Resets > latest {
			latest = w.Resets
		}
	}
	return latest
}

// signedOutSentence refuses a post and a listing while Codex has no
// sign-in, as its account read answers. A key counts only once its login
// stored it: the app-server does not use one from the environment.
const signedOutSentence = "OpenAI Codex has no sign-in it can use; sign it in on the program's terminal, with your plan or a key."

// unknownAccountSentence refuses a post while Codex's account read
// answered what the driver does not know: no sign-out.
const unknownAccountSentence = "OpenAI Codex's account answer is not one CYFR knows, so the post was not written; check its sign-in on the program's terminal."

// instructionsSentence refuses a post when Codex did not take the changed
// instructions that go before it.
const instructionsSentence = "OpenAI Codex did not take its changed instructions, so the post was not written; send it again."

// unrecordedSentence refuses a post whose changed instructions the folder
// cannot record: the stale record would hide the change after them.
const unrecordedSentence = "OpenAI Codex's changed instructions could not be recorded in its folder, so the post was not written; check that the program's folder can be written."

// takenUnknownSentence refuses a post Codex may have taken: its request
// was answered with an error that is no refusal of it, so the post is not
// written again, and a later start's `held` says whether the thread holds
// it.
const takenUnknownSentence = "OpenAI Codex answered the message with an error, so whether it took it is not known; it is not sent again."

// unreadAccountSentence refuses a post while Codex's account read failed:
// no sign-out.
const unreadAccountSentence = "OpenAI Codex's account could not be read, so the post was not written; send it again."

// errorSentence is the driver's one-line kind of an error of Codex's,
// which Codex's own words follow (completed). An account's error says only
// what the type tells: the account or key Codex ran with was refused, as
// the Claude Code driver says it. A post while Codex has no sign-in is
// refused as that (`signedOutSentence`).
func errorSentence(kind string) string {
	switch kind {
	case "authentication":
		return "The account or key OpenAI Codex used was refused; check its sign-in on the program's terminal, or a key in its settings"
	case "usage_limited":
		return "OpenAI Codex reported a usage limit used up"
	case "rate_limited":
		return "OpenAI Codex reported a rate limit"
	case "timed_out":
		return "OpenAI Codex's provider did not answer in time"
	case "overloaded":
		return "OpenAI Codex reported its provider overloaded"
	case "invalid_request":
		return "OpenAI Codex refused the request as invalid, or its context is full"
	case "unknown_model":
		return "OpenAI Codex does not know the model asked for"
	}
	return "OpenAI Codex reported an error of its provider"
}

// packRoots are the `skills/` folders of the athanor's packs in the space
// (`brainwire.Packs`), each a directory and no link, which Codex lists the
// skills of for this process alone (`skills/extraRoots/set`, which writes
// no configuration), naming each pack's as it names a root's: by the
// pack's manifest where it has one, else bare. A pack with none is not
// named; with no pack there are none, and nothing is sent.
func packRoots() []string {
	var roots []string
	for _, pack := range brainwire.Packs() {
		root := filepath.Join(pack, "skills")
		if info, err := os.Lstat(root); err == nil && info.IsDir() {
			roots = append(roots, root)
		}
	}
	return roots
}

// extraRootsLine names the start's skill roots to Codex for this process.
func extraRootsLine(id string, roots []string) []byte {
	return request(id, "skills/extraRoots/set", map[string]any{"extraRoots": roots})
}
