// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"fmt"
	"maps"
	"slices"
	"strings"
	"unicode"
	"unicode/utf16"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// The bridge (sdk/bridge.mjs) as the driver speaks to it: what starts it, the
// jobs written to it and the lines it answers, which carry the SDK's own
// types (sdk.d.ts of the version sdk/package.json pins).

// nodePath and bridgePath are the image's (Dockerfile.locus), each
// absolute, so no `node` of the person's is found in
// their place, and stubBinary is CYFR's MCP stdio server. Vars, so a test can
// put a stand-in there.
var (
	nodePath   = "/usr/local/bin/node"
	bridgePath = "/opt/cyfr/lib/claude-code/bridge.mjs"
	stubBinary = "/opt/cyfr/bin/cyfr-stub"
)

// bridgeArgv starts the bridge on the SDK in the row's folder `home`, where
// the program's install and its update put it.
func bridgeArgv(home string) []string {
	return []string{nodePath, bridgePath, sdk.Path(home, "sdk.mjs")}
}

// job is one line to the bridge.
func job(members map[string]any) []byte {
	line, _ := brainwire.Marshal(members)
	return line
}

// checkPrompt is the one short message a check sends.
const checkPrompt = "Reply with the single word OK."

// maxResultChars is what Claude Code takes from one tool call: a longer
// result it saves to a file and hands its model the file's name (its
// documentation of MCP output limits).
const maxResultChars = 50000

// accessChoices are the access choices the driver lists, each with the
// permission mode a session starts and resumes in; a start naming none runs
// in the first. In Default mode Claude Code asks before what its own rules do
// not allow, and what it asks is the person's to answer: the driver allows
// nothing (questions.go).
var accessChoices = []brainwire.Access[string]{
	{Choice: brainwire.Choice{ID: "default", Name: "Default mode"}, Native: "default"},
}

// reply is one line of the bridge's, by its `t`.
type reply struct {
	T       string          `json:"t"`
	Words   string          `json:"words"`
	Models  []listedModel   `json:"models"`
	Servers []string        `json:"servers"`
	Held    []string        `json:"held"`
	Bound   []sessionServer `json:"bound"`
	Message json.RawMessage `json:"message"`
	// A question's, an answer's.
	ID   string `json:"id"`
	Gone bool   `json:"gone"`
	// A check's outcome: the model asked for as the listing resolves it, what
	// Claude Code said it ran with, the tools it called and its result.
	Expected string      `json:"expected"`
	Init     *sdkMessage `json:"init"`
	Called   []string    `json:"called"`
	Error    string      `json:"error"`
	Result   *sdkMessage `json:"result"`
}

// listedModel is a ModelInfo, as far as the driver reads it.
type listedModel struct {
	Value       string   `json:"value"`
	DisplayName string   `json:"displayName"`
	Efforts     []string `json:"supportedEffortLevels"`
}

// sessionServer is an MCP server as a session names it.
type sessionServer struct {
	Name   string   `json:"name"`
	Source string   `json:"source"`
	Status string   `json:"status"`
	Tools  []string `json:"tools"`
}

// ours says that the server is one the driver set, connected, and holds
// exactly the tools `want`, sorted.
func (s sessionServer) ours(want []string) bool {
	return s.Source == "dynamic" && s.Status == "connected" && slices.Equal(slices.Sorted(slices.Values(s.Tools)), want)
}

// sdkMessage is an SDKMessage, as far as the driver reads it.
type sdkMessage struct {
	Type            string          `json:"type"`
	Subtype         string          `json:"subtype"`
	UUID            string          `json:"uuid"`
	ParentToolUseID string          `json:"parent_tool_use_id"`
	UserMessageIDs  []string        `json:"user_message_uuids"`
	Event           json.RawMessage `json:"event"`
	Message         json.RawMessage `json:"message"`
	Error           string          `json:"error"`
	RateLimitInfo   json.RawMessage `json:"rate_limit_info"`
	// An init's.
	Model   string          `json:"model"`
	Tools   []string        `json:"tools"`
	Servers []sessionServer `json:"mcp_servers"`
	// A result's.
	IsError        bool            `json:"is_error"`
	Result         string          `json:"result"`
	Errors         []string        `json:"errors"`
	StopReason     string          `json:"stop_reason"`
	TerminalReason string          `json:"terminal_reason"`
	APIErrorStatus int             `json:"api_error_status"`
	Usage          json.RawMessage `json:"usage"`
	ModelUsage     json.RawMessage `json:"modelUsage"`
}

// main is a message of the main session, not of a subagent's.
func (m *sdkMessage) main() bool { return m.ParentToolUseID == "" }

// failing is why a check's outcome is no answer, or "": it ran with a tool or
// a server, called one, answered from another model, or ended in anything but
// a success with words in it.
func (r *reply) failing() string {
	switch {
	case r.Result == nil || r.Init == nil:
		return "Claude Code ended CYFR's check without a result."
	case len(r.Init.Tools) > 0 || len(r.Init.Servers) > 0 || len(r.Called) > 0:
		return "Claude Code ran CYFR's check with tools it was started without, so the check does not count."
	case r.Error != "" || r.Result.IsError || r.Result.Subtype != "success":
		kind := statusKinds[r.Result.APIErrorStatus]
		if kind == "" {
			kind = errorKind(r.Error)
		}
		return brainwire.Reason(errorSentence(kind), []byte(strings.Join(append([]string{r.Result.Result}, r.Result.Errors...), "\n")))
	case r.Expected != "" && family(r.Init.Model) != family(r.Expected) || !r.answeredBy(r.Init.Model):
		return "Claude Code answered CYFR's check with another model than the one asked for."
	case strings.TrimSpace(r.Result.Result) == "":
		return "Claude Code answered CYFR's check with nothing."
	}
	return ""
}

// answeredBy says whether the result counts words written by `model`.
func (r *reply) answeredBy(model string) bool {
	entries, _ := usageOf(r.Result.ModelUsage)
	for name, counts := range entries {
		if family(name) == family(model) && counts["output_tokens"] > 0 {
			return true
		}
	}
	return false
}

// family is a model's name without the context window Claude Code writes
// after it (`[1m]`).
func family(model string) string {
	name, _, _ := strings.Cut(model, "[")
	return name
}

// cyfrServer is the name CYFR's server takes unless a server of the person's
// own holds it (serverFor).
const cyfrServer = "cyfr"

// serverFor is the name CYFR's server takes beside the servers Claude Code
// lists: `cyfr`, or else the first of `cyfr-2`, `cyfr-3`… that none of them
// takes (nameTaken), since a server set under the name of one of theirs would
// replace it for the session.
func serverFor(listed []string) string {
	name := cyfrServer
	for n := 2; nameTaken(name, listed); n++ {
		name = fmt.Sprintf("%s-%d", cyfrServer, n)
	}
	return name
}

// nameTaken says whether a tool of one of `others` could be spelled as one of
// the server `name`'s. Claude Code names a tool `mcp__<server>__<tool>`, each
// character of the server's name that is not a letter, a digit, `_` or `-`
// written `_`, so a server takes a name when its tools' prefix begins with
// that name's.
func nameTaken(name string, others []string) bool {
	return slices.ContainsFunc(others, func(other string) bool {
		return strings.HasPrefix(toolPrefix(toolNamePart(other)), toolPrefix(name))
	})
}

// toolNamePart is a server's name as Claude Code writes it in its tools'.
func toolNamePart(server string) string {
	return strings.Map(func(r rune) rune {
		if r == '_' || r == '-' || r < 128 && (unicode.IsLetter(r) || unicode.IsDigit(r)) {
			return r
		}
		return '_'
	}, server)
}

// toolPrefix begins the name of each tool of CYFR's server `server`.
func toolPrefix(server string) string { return "mcp__" + server + "__" }

// apiBlocks are the wire's content blocks in the Messages API's shapes.
func apiBlocks(blocks []brainwire.Block) []any {
	out := make([]any, 0, len(blocks))
	for _, b := range blocks {
		if b.Type == "text" {
			out = append(out, map[string]any{"type": "text", "text": b.Text})
			continue
		}
		out = append(out, map[string]any{
			"type":   b.Type,
			"source": map[string]any{"type": "base64", "media_type": b.MediaType, "data": b.Data},
		})
	}
	return out
}

// bounded is `content` within what Claude Code takes from one call, the
// rest named in a note.
func bounded(content string) string {
	total := len(utf16.Encode([]rune(content)))
	if total <= maxResultChars {
		return content
	}
	note := func(cut int) string {
		return fmt.Sprintf("\n…[CYFR cut this result at %d characters, what Claude Code takes from one call; %d more were not shown. Ask for a narrower part.]", maxResultChars, cut)
	}
	room := maxResultChars - len(utf16.Encode([]rune(note(total))))
	var kept strings.Builder
	used := 0
	for _, r := range content {
		width := len(utf16.Encode([]rune{r}))
		if used+width > room {
			break
		}
		used += width
		kept.WriteRune(r)
	}
	kept.WriteString(note(total - used))
	return kept.String()
}

// errorKind is the wire's error type for the error an assistant message
// carries (SDKAssistantMessageError).
func errorKind(err string) string {
	switch err {
	case "authentication_failed", "oauth_org_not_allowed", "account_on_hold", "verification_required",
		"cloud_credential_error":
		return "authentication"
	case "billing_error":
		return "usage_limited"
	case "rate_limit":
		return "rate_limited"
	case "overloaded":
		return "overloaded"
	case "invalid_request":
		return "invalid_request"
	case "model_not_found":
		return "unknown_model"
	}
	return "provider_error"
}

// statusKinds are the HTTP statuses of a failed request that say more than
// its message's error: Claude Code types a 529 and a timeout `server_error`.
var statusKinds = map[int]string{408: "timed_out", 429: "rate_limited", 504: "timed_out", 529: "overloaded"}

// refusalSentence is the driver's kind for a turn the model refused to
// answer (a result whose stop is `refusal`): no request of the
// person's was invalid, so it is said as what it is.
const refusalSentence = "Claude Code's model declined to answer this; rephrase the request, or choose another model"

// rateLimit is a limit Claude Code said was reached (SDKRateLimitInfo), which
// it says of a plan's limits alone.
type rateLimit struct {
	Status   string  `json:"status"`
	ResetsAt float64 `json:"resetsAt"`
}

// reached is the limit a `rate_limit_event` says was reached, or nil.
func reached(info json.RawMessage) *rateLimit {
	var limit rateLimit
	if json.Unmarshal(info, &limit) != nil || limit.Status != "rejected" {
		return nil
	}
	return &limit
}

func (l *rateLimit) sentence() string {
	if l.ResetsAt <= 0 {
		return errorSentence("usage_limited")
	}
	return errorSentence("usage_limited") + "; " + brainwire.UntilWords(int64(l.ResetsAt))
}

// errorSentence is the driver's one-line kind of an error of Claude Code's,
// which the program's own words follow (failure). An account's error says
// only what the type tells: the account or key it ran with was refused.
func errorSentence(kind string) string {
	switch kind {
	case "authentication":
		return "The account or key Claude Code used was refused; check its sign-in on the program's terminal, or a key in its settings"
	case "rate_limited":
		return "Claude Code reported a rate limit"
	case "usage_limited":
		return "Claude Code reported a usage limit reached"
	case "timed_out":
		return "Claude Code's request timed out"
	case "overloaded":
		return "Claude Code reported its provider overloaded"
	case "invalid_request":
		return "Claude Code refused the request as invalid"
	case "unknown_model":
		return "Claude Code does not know the model asked for"
	}
	return "Claude Code reported an error of its provider"
}

// countNames are the wire's counts by the names a ModelUsage gives them. Its
// thinking tokens are inside its output tokens and its cache writes of either
// lifetime inside its cache writes, so neither is counted again.
var countNames = map[string]string{
	"input_tokens":       "inputTokens",
	"output_tokens":      "outputTokens",
	"cache_read_tokens":  "cacheReadInputTokens",
	"cache_write_tokens": "cacheCreationInputTokens",
}

// turnNames are the same of a result's own `usage`.
var turnNames = map[string]string{
	"input_tokens":       "input_tokens",
	"output_tokens":      "output_tokens",
	"cache_read_tokens":  "cache_read_input_tokens",
	"cache_write_tokens": "cache_creation_input_tokens",
}

type counts = map[string]uint64

// usageOf is each model's counts of a result's `modelUsage`, and whether every
// one of them read; nil when it carries none.
func usageOf(raw json.RawMessage) (map[string]counts, bool) {
	var entries map[string]json.RawMessage
	if json.Unmarshal(raw, &entries) != nil || entries == nil {
		return nil, false
	}
	read, whole := map[string]counts{}, true
	for model, entry := range entries {
		if c, ok := countsOf(entry, countNames); ok && brainwire.IsID(model) {
			read[model] = c
		} else {
			whole = false
		}
	}
	return read, whole
}

func countsOf(raw json.RawMessage, names map[string]string) (counts, bool) {
	var usage map[string]json.RawMessage
	if json.Unmarshal(raw, &usage) != nil || usage == nil {
		return nil, false
	}
	read := counts{}
	for name, key := range names {
		var n uint64
		if !brainwire.IsCount(usage[key]) || json.Unmarshal(usage[key], &n) != nil {
			return nil, false
		}
		read[name] = n
	}
	return read, true
}

// ledger is what the session has counted so far. A result's `modelUsage` is a
// running total of every request of the session's, its subagents' and side
// requests included, so what a result adds is its total less the last one's.
// A resumed session's begins with what its earlier processes counted, which
// nothing says apart (`known` is false until its first result): that result
// is said by its own `usage`, the main requests' alone, and so `partial`.
type ledger struct {
	known bool
	total map[string]counts
	// model is the one the turn under way runs on.
	model string
}

func (l *ledger) result(m sdkMessage) (string, []brainwire.ModelCounts) {
	total, whole := usageOf(m.ModelUsage)
	// A result written as a session failed carries an empty total.
	if total == nil || len(total) == 0 && len(l.total) > 0 {
		return "unavailable", nil
	}
	last, known := l.total, l.known
	if !whole {
		// A model whose entry did not read stands where it last did.
		for model, c := range last {
			if _, read := total[model]; !read {
				total[model] = c
			}
		}
	}
	l.total, l.known = total, true
	if !known {
		c, ok := countsOf(m.Usage, turnNames)
		if !ok || !brainwire.IsID(l.model) {
			return "unavailable", nil
		}
		return "partial", []brainwire.ModelCounts{{Model: l.model, Counts: c}}
	}
	// A total below the last began anew.
	for model, c := range last {
		for name, n := range c {
			if total[model][name] < n {
				last = nil
			}
		}
	}
	read := "complete"
	if !whole {
		read = "partial"
	}
	models := []brainwire.ModelCounts{}
	for _, model := range slices.Sorted(maps.Keys(total)) {
		added, any := counts{}, false
		for name, n := range total[model] {
			added[name] = n - last[model][name]
			any = any || added[name] > 0
		}
		if any && len(models) < brainwire.MaxList {
			models = append(models, brainwire.ModelCounts{Model: model, Counts: added})
		}
	}
	return read, models
}
