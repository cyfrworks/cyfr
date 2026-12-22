// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"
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
	// own servers and none of them replaced (session.go).
	binds binding
	// checks is the disposable session of the driver's own a check asks,
	// nil for a program with no documented way to run one with no tool.
	checks *checking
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
	// servers are the words after the row's command with which the program
	// prints its configuration, whose servers `names` reads: CYFR's takes a
	// name none of them has.
	servers []string
	names   func(out []byte) ([]string, bool)
	// from is the first version whose own documented rule keeps a client's
	// server and one of the person's from hiding each other, and prefix
	// what CYFR's then takes a name of. An earlier version is given no tools.
	from   [3]int
	prefix string
}

// checking is the folder and the mode of a check's session: `files` are
// its configuration, by the program's documented names in the folder, which
// make the mode `mode` one that has no tool.
type checking struct {
	mode  string
	files map[string]string
}

// profiles are the programs the driver runs as, by the name it runs under.
var profiles = map[string]*profile{antigravity.name: antigravity, opencode.name: opencode, cursor.name: cursor}

// programOf is the profile's program, titled as the profile is.
func programOf(p *profile) brainwire.Program {
	program := p.program
	program.Title = p.title
	if p.checks != nil {
		program.Checks = func(*brainwire.Probe) bool { return true }
	}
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
// this process made. It is offered no
// check: a main agent with `excludeDefaultComponents: true` and `tools: []`
// was still given `manage_task` at 1.5.16 and 1.6.1, and the reading of MCP
// resources beside a server of the person's. A removed session leaves its
// logs and artifacts.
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
	// client the name it gave (1.5.26, 1.6.1), so CYFR's takes one no other
	// server can hold, made up for each process: a call is CYFR's by exactly
	// that name (mcpCall), and never one of the person's.
	binds:   binding{from: [3]int{1, 5, 26}, prefix: "cyfr-tools-"},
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
	// It prints each configuration document it reads, the folder's and the
	// home's, each server under `mcp.servers` by name, every secret value
	// masked, and leaves no server of its own running. A client's server
	// replaces a configured one of its name.
	binds: binding{servers: []string{"debug", "config", "--standalone"}, names: openCodeServers},
	// An agent's own rules come after every other, and the last one that
	// matches wins: this one is denied every tool, whatever the person's
	// configuration allows. The title is a second request, to a model of
	// OpenCode's choosing. `.opencode` is read after every folder's own file.
	checks: &checking{mode: "cyfr-check", files: map[string]string{".opencode/opencode.json": `{
  "agents": {
    "title": {"disabled": true},
    "cyfr-check": {
      "mode": "primary",
      "description": "Answers CYFR's check.",
      "system": "Answer in a word or two.",
      "permissions": [{"action": "*", "resource": "*", "effect": "deny"}]
    }
  }
}
`}},
	// A call of CYFR's is one whose name is, exactly, the name OpenCode
	// spells for one of the start's tools on CYFR's server (openCodeName);
	// any other, a person's server's whatever its name, is not.
	mcpCall: func(d *driver, name string, _ json.RawMessage) (string, string, bool) {
		for _, t := range d.tools {
			if d.server != "" && name == openCodeName(d.server)+"_"+openCodeName(t.Name) {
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

// openCodeServers are the servers' names under `mcp.servers` in each
// configuration document `debug config` prints.
func openCodeServers(out []byte) ([]string, bool) {
	var sources []struct {
		Info struct {
			MCP struct {
				Servers map[string]json.RawMessage `json:"servers"`
			} `json:"mcp"`
		} `json:"info"`
	}
	if json.Unmarshal(out, &sources) != nil || sources == nil {
		return nil, false
	}
	names := []string{}
	for _, s := range sources {
		for name := range s.Info.MCP.Servers {
			names = append(names, name)
		}
	}
	return names, true
}

// cursor is Cursor's agent, `cursor-agent acp`, which Cursor's installer
// puts in `~/.local/share/cursor-agent/versions/` as a tree, linked from
// `~/.local/bin/cursor-agent`, driven by what it advertises and by its own
// help alone, since Cursor's pages for it are not to be had. At
// 2026.12.15-99da7c2 it advertises to load and to list sessions and to take
// images, and neither a `systemPrompt` nor embedded context, nor a removal
// or a close of a session. So it has no way to be given instructions, and a
// start that carries some ends; it lists no models but a running session's;
// it is given no tools, since its listing of the person's servers starts
// them; and it has no check and no removal. A second prompt cancels the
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
