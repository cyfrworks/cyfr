// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"regexp"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/drivers"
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
	// program is the program as its vendor installs and updates it, and its
	// floor (brainwire.Program), its title the profile's.
	program brainwire.Program
	// steers says a second prompt while a turn runs steers that turn;
	// otherwise a post mid-turn is answered `later`.
	steers bool
	// audience says the program hands a text block whose audience is the
	// assistant alone to its model outside the person's message, its
	// documented place for context, which carries the instructions where it
	// advertises no `systemPrompt`.
	audience bool
	// binds is how CYFR's tools are bound in a session, beside the person's
	// own servers.
	binds binding
	// forget removes a session by a documented command of the program's;
	// nil for one that does by ACP's session/delete, where it advertises it.
	// forgets is the first version that has it.
	forget  func(d *driver, stop <-chan struct{}, session string) left
	forgets [3]int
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
	// seconds or 0, from an error's typed `data`, "" where it names none.
	failure func(data json.RawMessage, now time.Time) (kind string, resets int64)
	// childMeta, where it is set, is the `_meta` member by which the
	// program marks a session update as a sub-agent's: such an update is
	// none of the turn's (driver.go's update).
	childMeta string
	// access is the choices the driver lists, each named as the program
	// names its mode.
	access []brainwire.Access[nativeAccess]
}

// nativeAccess is a choice's native setting: the session's mode, as its
// `mode` config option names one. A mode may still ask the person, and the
// driver answers for no one.
type nativeAccess struct{ mode string }

// binding is how CYFR's server is kept apart from the person's own.
type binding struct {
	// name is CYFR's server's in a start that goes on with `session`, or
	// makes one where it is empty; nil for a program with no documented way
	// to keep the two apart.
	name func(session string) string
	// from is the first version whose own documented rule keeps a client's
	// server and one of the person's from hiding each other. An earlier
	// version is given no tools.
	from [3]int
}

// profiles are the programs the driver runs as, by the name it runs under.
var profiles = map[string]*profile{antigravity.name: antigravity, opencode.name: opencode, cursor.name: cursor}

// programOf is the profile's program, titled as the profile is.
func programOf(p *profile) brainwire.Program {
	program := p.program
	program.Title = p.title
	// Built here, since each is of the whole profile.
	switch p {
	case cursor:
		program.Account = acpAccount(p)
	case antigravity:
		program.Account = agyAccount
	}
	return program
}

// antigravity is Antigravity's standalone CLI, `agy acp`, which Google's
// installer puts in `~/.local/bin` as one file, driven by its ACP page and
// the headless, changelog and saved-session pages of its CLI. Its instructions are
// embedded context, since its system prompt has a private place alone. In
// its `default` mode it asks the person before a call of any MCP tool,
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
		// Seen in Antigravity 1.6.1: a Google page, opened on any machine,
		// and its code, or the address landed on, pasted into the terminal.
		SignIn: brainwire.SignIn{Words: []string{"acp", "--login"}}},
	steers: true,
	// Beside a server of its name the program renames CYFR's and tells no
	// client the name it gave (1.5.26, 1.6.1), so CYFR's takes one that
	// cannot be read in this source (agyServer), where a folder the person
	// opens could carry a server of it: a call is CYFR's by exactly the name
	// this process gave (mcpCall).
	binds:   binding{from: [3]int{1, 5, 26}, name: agyServer},
	forget:  agyForget,
	forgets: [3]int{1, 5, 19},
	mcpCall: func(_ *driver, name string, input json.RawMessage) (string, string, bool) {
		var call struct {
			Server string `json:"ServerName"`
			Tool   string `json:"ToolName"`
		}
		ok := name == "call_mcp_tool" && json.Unmarshal(input, &call) == nil && call.Server != "" && call.Tool != ""
		return call.Server, call.Tool, ok
	},
	command: "CommandLine",
	counts: map[string][]string{"input_tokens": {"inputTokens"}, "output_tokens": {"outputTokens"},
		"cache_read_tokens": {"cachedReadTokens"}, "cache_write_tokens": {"cachedWriteTokens"}},
	signedOutSentence: "Antigravity has no sign-in it can use; sign it in on the Programs page.",
	access: []brainwire.Access[nativeAccess]{
		{Choice: brainwire.Choice{ID: "full-access", Name: "Default"}, Native: nativeAccess{mode: "default"}},
	},
}

// agyServer is the name CYFR's server takes in Antigravity, which tells its
// model the name ahead of the session's words. It is made of the session's own
// id, which only the person's space and CYFR hold, so each process that goes
// on with the session sends the same words and the provider's cache of them
// holds. A session that has no id yet has one made up.
func agyServer(session string) string {
	of := brainwire.RandomHex(8)
	if session != "" {
		sum := sha256.Sum256([]byte(session))
		of = hex.EncodeToString(sum[:8])
	}
	return "cyfr-tools-" + of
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
// for any silent program. A sub-agent's result makes it work on after its
// turn has ended, outside any prompt: that work is not shown.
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
		SignIn:  brainwire.SignIn{Words: []string{"acp", "--login"}},
		Account: openCodeAccount},
	audience: true,
	// A client's server replaces a configured one of its name (2.4.1,
	// 2.6.7), and the name is letters and digits alone, which OpenCode spells
	// as they are (openCodeName): what is bound under it is CYFR's.
	binds: binding{name: func(string) string { return openCodeServer }},
	// A call of CYFR's is one whose name is, exactly, the name OpenCode
	// spells for one of the start's tools on CYFR's server (openCodeName);
	// any other, a person's server's whatever its name, is not.
	mcpCall: func(d *driver, name string, _ json.RawMessage) (string, string, bool) {
		for _, t := range d.tools {
			if d.server != "" && name == d.server+"_"+openCodeName(t.Name) {
				return d.server, t.Name, true
			}
		}
		return "", "", false
	},
	command: "command",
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

// openCodeFailure reads what OpenCode's page has in a failed prompt's error
// `data`: the failure's `errorName`, and the provider's `status` and
// `retryAfterMs` where it sent them.
func openCodeFailure(raw json.RawMessage, now time.Time) (string, int64) {
	var data struct {
		Name   string  `json:"errorName"`
		Status int     `json:"status"`
		After  float64 `json:"retryAfterMs"`
	}
	_ = json.Unmarshal(raw, &data)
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

// openCodeServer is the name CYFR's server takes in OpenCode: letters and
// digits alone, and not one a person gives a server of their own.
const openCodeServer = "cyfrbuiltin"

// openCodeUnnamed are the characters OpenCode replaces with `_` in a tool's
// name: all but letters, digits, `_` and `-` (its MCP servers page, Names).
var openCodeUnnamed = regexp.MustCompile(`[^A-Za-z0-9_-]`)

// openCodeName is a tool's name as OpenCode spells it in `<server>_<tool>`.
func openCodeName(name string) string { return openCodeUnnamed.ReplaceAllString(name, "_") }

// cursor is Cursor's agent, `cursor-agent acp`, which Cursor's installer
// puts in `~/.local/share/cursor-agent/versions/` as a tree, linked from
// `~/.local/bin/cursor-agent`, driven by what it advertises and by its own
// help alone, since Cursor's pages for it are not to be had. At
// 2026.12.15-99da7c2 it advertises to load and to list sessions and to take
// images, and neither a `systemPrompt` nor embedded context, nor a removal
// or a close of a session. So it has no way to be given instructions, and a
// start that carries some ends; it lists no models but a running session's;
// it is given no tools, since its listing of the person's servers starts
// them; and it has no removal. A second prompt cancels the
// running one, so a message mid-turn is answered `later`.
var cursor = &profile{
	name:  "cyfr-cursor",
	title: drivers.Named("cyfr-cursor").Title,
	tools: drivers.Named("cyfr-cursor").Tools,
	args:  []string{"acp"},
	program: brainwire.Program{Word: drivers.Named("cyfr-cursor").Program, Install: "curl https://cursor.com/install -fsS | bash",
		// Its own help (2026.12.15-99da7c2) names it: "agent update [options]:
		// Update Cursor Agent to the latest version", `agent` and
		// `cursor-agent` being one file as its installer leaves them.
		Update: []string{"update"}, VersionWords: []string{"--version"}, VersionLine: "%s", Floor: [3]int{2026, 11, 22},
		// Seen in Cursor 2026.12.15-99da7c2: a page of Cursor's, opened on
		// any machine, the login waiting for the sign-in there. Its help
		// documents NO_OPEN_BROWSER, which keeps it from looking for a
		// browser on the box first.
		SignIn: brainwire.SignIn{Words: []string{"login"}, Env: []string{"NO_OPEN_BROWSER=1"}}},
	mcpCall:           func(*driver, string, json.RawMessage) (string, string, bool) { return "", "", false },
	signedOutSentence: "Cursor has no sign-in it can use; sign it in on the Programs page.",
	access: []brainwire.Access[nativeAccess]{
		{Choice: brainwire.Choice{ID: "full-access", Name: "Agent"}, Native: nativeAccess{mode: "agent"}},
	},
}
