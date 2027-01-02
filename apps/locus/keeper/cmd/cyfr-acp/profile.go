// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/drivers"
	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

// profile is what one program differs in under the one ACP driver: data,
// and the few hooks where its documented ways are its own commands. The
// driver's name picks it (profiles), and every other step is the driver's,
// the same for each, on what the program advertises.
type profile struct {
	// name is the driver's name, which a row's command starts with, and
	// title the program's name as a person reads it in the driver's words.
	name, title string
	// tools are what the program takes of a turn's tools, as its driver is
	// declared.
	tools drivers.Tools
	// args follow the row's own command to start the program's ACP server.
	args []string
	// env is set for each of the program's processes the driver starts, and
	// never on the person's terminal.
	env []string
	// program is the program as its vendor installs and updates it, and its
	// floor (brainwire.Program), its title the profile's.
	program brainwire.Program
	// steers says a second prompt while a turn runs steers that turn;
	// otherwise a post mid-turn is answered `later`.
	steers bool
	// rules says a new session takes the instructions as the `rules` of its
	// `_meta`, and keeps them.
	rules bool
	// binds is the first version whose own rule keeps a client's server from
	// being hidden behind one of the person's of its name, so that CYFR's
	// tools can be bound beside the person's own servers. An earlier version
	// is given none.
	binds [3]int
	// removal are the words of the program's documented command that removes
	// the session named after them, nil for one that does by ACP's
	// session/delete, where it advertises it. hasRemoval is the first
	// version that has it.
	removal    []string
	hasRemoval [3]int
	// saysElse, where it is set, says a refusal to go on with a session is
	// the program's typed word of something else than that it lacks it
	// (driver.go's says).
	saysElse func(*rpcError) bool
	// mcpCall is the server and tool a tool call names when it is a call of
	// an MCP server's, by the tool's name and its input.
	mcpCall func(d *driver, name string, input json.RawMessage) (server, tool string, ok bool)
	// command is the member of a call's input that holds the command it
	// runs, as the program's own pages show it (own.go's detail).
	command string
	// counts are the wire's counts by the usage names each sums, as the
	// program reports them: measured on the program with a model service of
	// known counts, since ACP has cached input inside the input and neither
	// program counts it so. Each is partial: a turn's title request, and
	// OpenCode's child sessions, are in no prompt's usage.
	counts map[string][]string
	// signedOutSentence refuses a post while signed out, and
	// refusedSentence, where it is set, is the kind of an authentication
	// error in the program's own terms.
	signedOutSentence, refusedSentence string
	// failure reads the wire's error type and when a limit lifts, in Unix
	// seconds or 0, from an error's code and typed `data`, "" where it names
	// none.
	failure func(e *rpcError, now time.Time) (kind string, resets int64)
	// usage, where it is set, reads a prompt's usage from its answer's `_meta`,
	// for a program that gives none in ACP's place.
	usage func(meta map[string]json.RawMessage) json.RawMessage
	// childMeta, where it is set, is the `_meta` member by which the
	// program marks a session update as a sub-agent's: such an update is
	// none of the turn's (driver.go's update).
	childMeta string
	// turnMeta, where it is set, is the `_meta` member of a notification by
	// which the program names the turn it is of: one of a sub-agent's, or of a
	// call whose turn is over, has none, and is none of the turn's either.
	turnMeta string
	// soFar, where it is set, reads the usage of a prompt so far from a
	// `usage_update`'s `_meta`: such a program tells it after each of the
	// model's answers, and answers the prompt only once what the prompt left
	// running has ended (driver.go's whole).
	soFar func(meta map[string]json.RawMessage) json.RawMessage
	// leaves, where it is set, reads from a completed call's output the process
	// it left running, 0 for none.
	leaves func(output json.RawMessage) int
	// access is the choices the driver lists, each named as the program
	// names its mode.
	access []brainwire.Access[nativeAccess]
}

// nativeAccess is a choice's native setting: the session's mode, as its
// `mode` config option names one, or none for the mode a session begins in,
// where the program has no such option. A mode may still ask the person, and the
// driver answers for no one.
type nativeAccess struct{ mode string }

// profiles are the programs the driver runs as, by the name it runs under.
var profiles = map[string]*profile{antigravity.name: antigravity, opencode.name: opencode, grok.name: grok}

// programOf is the profile's program, titled as the profile is.
func programOf(p *profile) brainwire.Program {
	program := p.program
	program.Title = p.title
	if p == antigravity {
		// Built here, since it is of the whole profile.
		program.Account = agyAccount
	}
	return program
}

// antigravity is Antigravity's standalone CLI, `agy acp`, which Google's
// installer puts in `~/.local/bin` as one file, driven by its ACP page and
// the headless, changelog and saved-session pages of its CLI. In its `default` mode it asks the person before a call of any MCP tool,
// CYFR's among them, unless their own settings allow it, and its request
// names the server in the call's input (`ServerName`), CYFR's by the name
// this process gave. A removed session leaves its logs and artifacts.
var antigravity = &profile{
	name:  "cyfr-antigravity",
	title: drivers.Named("cyfr-antigravity").Title,
	tools: drivers.Named("cyfr-antigravity").Tools,
	args:  []string{"acp"},
	program: brainwire.Program{Word: drivers.Named("cyfr-antigravity").Program, Install: "curl -fsSL https://antigravity.google/cli/install.sh | bash",
		Update: []string{"update"}, VersionWords: []string{"--version"}, VersionLine: "%s", Floor: [3]int{1, 5, 16},
		// Its sign-in is its own start, which its documentation has beside
		// `acp --login`: that one leaves out what it asks first. Seen in
		// Antigravity 1.6.7: how to sign in, a Google page, opened on any
		// machine, and its code pasted into the terminal; then its colours, its
		// terms and whether it trusts its folder. What is answered already it
		// does not ask again, and it then waits for a message.
	},
	steers: true,
	// From this version on it shows its model a client's tools by name and has
	// it read each as it needs it, so a list of any length is whole; an earlier
	// one dropped tools from a long one without a word. Beside a server of its
	// name it renames CYFR's and tells no client the name it
	// gave (1.5.26, 1.6.1). A call is CYFR's by exactly the name this process gave
	// (mcpCall).
	binds:      [3]int{1, 5, 26},
	removal:    agyRemoval,
	hasRemoval: [3]int{1, 5, 19},
	mcpCall: func(_ *driver, name string, input json.RawMessage) (string, string, bool) {
		var call struct {
			Server string `json:"ServerName"`
			Tool   string `json:"ToolName"`
		}
		ok := name == "call_mcp_tool" && json.Unmarshal(input, &call) == nil && call.Server != "" && call.Tool != ""
		return call.Server, call.Tool, ok
	},
	command: "CommandLine",
	soFar: func(meta map[string]json.RawMessage) json.RawMessage {
		var own struct {
			Turn json.RawMessage `json:"turnUsage"`
		}
		_ = json.Unmarshal(meta["antigravity"], &own)
		return own.Turn
	},
	counts: map[string][]string{"input_tokens": {"inputTokens"}, "output_tokens": {"outputTokens"},
		"cache_read_tokens": {"cachedReadTokens"}, "cache_write_tokens": {"cachedWriteTokens"}},
	signedOutSentence: "Antigravity has no sign-in it can use; sign it in on the Programs page.",
	access: []brainwire.Access[nativeAccess]{
		{Choice: brainwire.Choice{ID: "full-access", Name: "Default"}, Native: nativeAccess{mode: "default"}},
	},
}

// opencode is OpenCode 2's `opencode acp`, which its v2 installer puts in
// `~/.opencode/bin`, a folder of its own that a kept program's PATH lacks,
// so its word is that path in the row's folder. A session runs one prompt
// at a time. It shows its model no MCP server's tool as a tool: CYFR's,
// like a person's, are called from JavaScript inside its own tool
// `execute`, so the person sees `execute` running, and each of CYFR's calls
// in it as an ask beside it; a person who denies `execute` has them listed
// as `<server>_<tool>`. While its provider cannot be reached it retries
// without end, saying so only in session_info_update notices, which the
// driver drops: no notice is work, so CYFR's silence clock ends the turn as
// for any silent program. A background command's end, or a sub-agent's result,
// makes it work on after its turn has ended, outside any prompt, and it tells no
// end of that.
var opencode = &profile{
	name:  "cyfr-opencode",
	title: drivers.Named("cyfr-opencode").Title,
	tools: drivers.Named("cyfr-opencode").Tools,
	args:  []string{"acp"},
	program: brainwire.Program{Word: drivers.Named("cyfr-opencode").Program, Install: "curl -fsSL https://opencode.ai/v2/install | bash",
		Update: []string{"upgrade"}, VersionWords: []string{"--version"}, VersionLine: "opencode v%s", Floor: [3]int{2, 4, 1},
		// Its free models need no sign-in. Seen in OpenCode 2.6.6: a menu
		// of providers, each then a page and a code, an address to paste
		// back or a key, so any machine's browser does.
		SignIn:  []string{"acp", "--login"},
		Account: openCodeAccount,
		KeyEnv:  openCodeKeys},
	// A client's server replaces a configured one of its name (2.4.1, 2.6.7).
	binds: [3]int{2, 4, 1},
	// A call is CYFR's by exactly the name OpenCode spells for one of the
	// start's tools on CYFR's server (openCodeName). A server whose name
	// begins with CYFR's can be spelled the same, `<server>_a` with a tool
	// `b` as `<server>` with a tool `a_b`: serverName keeps one from being
	// named so ahead of time.
	mcpCall: func(d *driver, name string, _ json.RawMessage) (string, string, bool) {
		for _, t := range d.tools {
			if d.server != "" && name == d.server+"_"+openCodeName(t.Name) {
				return d.server, t.Name, true
			}
		}
		return "", "", false
	},
	command: "command",
	// A shell's background command: completed for the turn, and running on.
	leaves: func(output json.RawMessage) int {
		var shell struct {
			Metadata struct {
				Status string `json:"status"`
				PID    int    `json:"pid"`
			} `json:"metadata"`
		}
		_ = json.Unmarshal(output, &shell)
		if shell.Metadata.Status != "running" {
			return 0
		}
		return shell.Metadata.PID
	},
	counts: map[string][]string{"input_tokens": {"inputTokens"}, "output_tokens": {"outputTokens", "thoughtTokens"},
		"cache_read_tokens": {"cachedReadTokens"}, "cache_write_tokens": {"cachedWriteTokens"}},
	signedOutSentence: "OpenCode has no provider it can use; connect one with Sign in on the Programs page.",
	// A provider's 401 is that provider refusing the credential OpenCode
	// holds for it.
	refusedSentence: "OpenCode's provider refused the credential OpenCode holds for it; connect that provider again with Sign in on the Programs page",
	failure:         openCodeFailure,
	childMeta:       "opencode/child-session",
	access: []brainwire.Access[nativeAccess]{
		{Choice: brainwire.Choice{ID: "full-access", Name: "Build"}, Native: nativeAccess{mode: "build"}},
	},
}

// openCodeKeys has OpenCode ask each provider at the driver, by the settings
// its providers page has for one behind a proxy, in the configuration a
// variable carries: nothing of it is written in the person's folder, and it
// goes before what they set there. A provider's own path of its API's version
// stands in the address, as OpenCode's own address for Anthropic has it.
func openCodeKeys(keys []keyrelay.Key) ([]string, error) {
	providers := map[string]any{}
	for _, k := range keys {
		at := k.At()
		if k.Provider == "anthropic" {
			at += "/v1"
		}
		providers[k.Provider] = map[string]any{"settings": map[string]any{"baseURL": at, "apiKey": k.Token}}
	}
	content, err := json.Marshal(map[string]any{"providers": providers})
	return []string{"OPENCODE_CONFIG_CONTENT=" + string(content)}, err
}

// openCodeFailure reads what OpenCode's page has in a failed prompt's error
// `data`: the failure's `errorName`, and the provider's `status` and
// `retryAfterMs` where it sent them.
func openCodeFailure(e *rpcError, now time.Time) (string, int64) {
	var data struct {
		Name   string  `json:"errorName"`
		Status int     `json:"status"`
		After  float64 `json:"retryAfterMs"`
	}
	_ = json.Unmarshal(e.Data, &data)
	var resets int64
	if data.After > 0 {
		resets = (now.UnixMilli() + int64(data.After) + 999) / 1000
	}
	switch data.Name {
	case "provider.rate-limit":
		return "rate_limited", resets
	case "provider.free-limit", "provider.go-limit", "provider.budget-limit", "provider.model-budget-limit", "provider.quota",
		"provider.chatgpt-limit", "provider.chatgpt-workspace-limit":
		return "usage_limited", resets
	case "provider.auth":
		return "authentication", 0
	case "provider.timeout":
		return "timed_out", 0
	case "provider.invalid-request":
		return "invalid_request", 0
	}
	switch data.Status {
	case 401, 403:
		return "authentication", 0
	case 429:
		return "rate_limited", resets
	case 408, 504:
		return "timed_out", 0
	case 503, 529:
		return "overloaded", resets
	}
	return "", 0
}

// openCodeUnnamed are the characters OpenCode replaces with `_` in a tool's
// name: all but letters, digits, `_` and `-` (its MCP servers page, Names).
var openCodeUnnamed = regexp.MustCompile(`[^A-Za-z0-9_-]`)

// openCodeName is a tool's name as OpenCode spells it in `<server>_<tool>`.
func openCodeName(name string) string { return openCodeUnnamed.ReplaceAllString(name, "_") }

// grok is Grok Build's `grok agent stdio`, which xAI's installer puts in
// `~/.grok/bin`, linked from `~/.local/bin/grok`, driven by the guide it
// ships with itself and its docs' pages: a process of its own for each
// session, never the shared leader the person's own settings may name
// (`--no-leader`). Its session keeps the instructions it began with, in its
// system prompt, whatever a later start names; those lead that start's first
// prompt instead. A second prompt waits its turn, so a message mid-turn is
// answered `later`. In its `Agent` mode it asks the person before what it
// runs and writes, and before a call of any MCP tool, its request naming the
// server. Refused once, it ends its whole turn as cancelled. Its question to
// the person is a request of its own that no page of it documents, so its
// documented switch turns that tool off, and it asks in its words. While its
// model service is overloaded it retries, saying so in notices of its own,
// which are no work.
var grok = &profile{
	name:  "cyfr-grok",
	title: drivers.Named("cyfr-grok").Title,
	tools: drivers.Named("cyfr-grok").Tools,
	args:  []string{"agent", "--no-leader", "stdio"},
	env:   []string{"GROK_ASK_USER_QUESTION=0"},
	program: brainwire.Program{Word: drivers.Named("cyfr-grok").Program, Install: "curl -fsSL https://x.ai/cli/unified/install.sh | bash",
		// It names its build and its channel after the version.
		Update: []string{"update"}, VersionWords: []string{"--version"}, VersionLine: "grok %s (*", Floor: [3]int{2, 0, 25},
		// Seen in Grok Build 2.0.25: a menu of two accounts, Cursor's and
		// xAI's, each then a page opened on any machine, the login waiting
		// for the sign-in there.
		SignIn:   []string{"login"},
		Account:  grokAccount,
		KeyEnv:   grokKeys,
		SignedIn: grokSignedIn},
	rules: true,
	// Beside a server of its name in the person's own settings the client's is
	// the one called; beside one in the folder's neither starts, and a start
	// whose tools were not listed ends (2.0.25).
	binds:      [3]int{2, 0, 25},
	removal:    []string{"sessions", "delete"},
	hasRemoval: [3]int{2, 0, 25},
	// Seen in 2.0.25: a session it lacks is FS_NOT_FOUND, which names none, and
	// one another of its processes holds is held_by_other_process, which its
	// listing leaves out.
	saysElse: func(e *rpcError) bool {
		var data struct {
			Code string `json:"code"`
		}
		_ = json.Unmarshal(e.Data, &data)
		return data.Code != "" && data.Code != "FS_NOT_FOUND"
	},
	// Its settings page spells an MCP server's tool `<server>__<tool>`. A call
	// is CYFR's by exactly that name of one of the start's tools: Grok's own
	// `mcp_auth` under CYFR's server is not, nor a tool of a server whose name
	// begins with CYFR's, but where CYFR's tool has a `__` of its own, as an
	// outside one does: `<server>__a` with a tool `b` is spelled as `<server>`
	// with a tool `a__b`, and serverName keeps one from being named so ahead of
	// time. Another server's is named where its name splits one way alone.
	mcpCall: func(d *driver, _ string, input json.RawMessage) (string, string, bool) {
		var call struct {
			Name string `json:"tool_name"`
		}
		_ = json.Unmarshal(input, &call)
		for _, t := range d.tools {
			if d.server != "" && call.Name == d.server+"__"+t.Name {
				return d.server, t.Name, true
			}
		}
		server, tool, ok := strings.Cut(call.Name, "__")
		ok = ok && server != "" && tool != "" && !strings.HasPrefix(tool, "_") && !strings.Contains(tool, "__")
		return server, tool, ok && server != d.server
	},
	command: "command",
	leaves: func(output json.RawMessage) int {
		var shell struct {
			Type string `json:"type"`
			PID  int    `json:"pid"`
		}
		_ = json.Unmarshal(output, &shell)
		if shell.Type != "BackgroundTaskStarted" {
			return 0
		}
		return shell.PID
	},
	usage: grokUsage,
	counts: map[string][]string{"input_tokens": {"inputTokens"}, "output_tokens": {"outputTokens"},
		"cache_read_tokens": {"cachedReadTokens"}, "cache_write_tokens": {"cacheCreationTokens"}},
	signedOutSentence: "Grok Build has no sign-in it can use; sign it in on the Programs page.",
	// Which of the two was refused, its error does not say.
	refusedSentence: "Grok Build's model service refused its sign-in or the key set for the model; sign in again on the Programs page, or change that key where it is set",
	failure:         grokFailure,
	turnMeta:        "promptId",
	access: []brainwire.Access[nativeAccess]{
		{Choice: brainwire.Choice{ID: "full-access", Name: "Agent"}},
	},
}

// grokKeys has Grok ask xAI at the driver, by the two variables its settings
// page has for a key and for where one is used. The address names the token
// too, since Grok asks some of what it asks there without the key.
func grokKeys(keys []keyrelay.Key) ([]string, error) {
	if len(keys) != 1 || keys[0].Provider != "xai" {
		return nil, errors.New("Grok Build asks xAI alone with a key")
	}
	return []string{"GROK_XAI_API_BASE_URL=" + keys[0].At(), "XAI_API_KEY=" + keys[0].Token}, nil
}

// grokUsage is the usage Grok's page has in a prompt answer's `_meta`, whose
// input is the whole prompt's, with its cached parts taken out of it. Where
// its model service gave none, Grok writes zeros, with no model call and no
// model named: no usage.
func grokUsage(meta map[string]json.RawMessage) json.RawMessage {
	var usage map[string]json.RawMessage
	var counts struct {
		Input   uint64                     `json:"inputTokens"`
		Read    uint64                     `json:"cachedReadTokens"`
		Written uint64                     `json:"cacheCreationTokens"`
		Calls   uint64                     `json:"modelCalls"`
		Models  map[string]json.RawMessage `json:"modelUsage"`
	}
	if json.Unmarshal(meta["usage"], &usage) != nil || json.Unmarshal(meta["usage"], &counts) != nil {
		return meta["usage"]
	}
	if counts.Calls == 0 || len(counts.Models) == 0 {
		return nil
	}
	if counts.Read+counts.Written > counts.Input {
		return meta["usage"]
	}
	usage["inputTokens"], _ = json.Marshal(counts.Input - counts.Read - counts.Written)
	whole, _ := json.Marshal(usage)
	return whole
}

// grokFailure reads a failed prompt's error by the status of the model
// service's answer in its `data`, or by the code Grok gives a rate limit.
// It says of none when it lifts.
func grokFailure(e *rpcError, _ time.Time) (string, int64) {
	var data struct {
		Status int `json:"http_status"`
	}
	_ = json.Unmarshal(e.Data, &data)
	switch {
	case e.Code == -32003 || data.Status == 429:
		return "rate_limited", 0
	case data.Status == 401 || data.Status == 403:
		return "authentication", 0
	case data.Status == 402:
		return "usage_limited", 0
	case data.Status == 400:
		return "invalid_request", 0
	case data.Status == 408 || data.Status == 504:
		return "timed_out", 0
	case data.Status == 503 || data.Status == 529:
		return "overloaded", 0
	}
	return "", 0
}
