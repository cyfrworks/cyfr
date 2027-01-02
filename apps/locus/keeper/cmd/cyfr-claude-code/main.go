// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

// Command cyfr-claude-code drives Claude Code as a brain of CYFR's. It is
// the start of a `driven` program row's command, before the harness's own:
//
//	cyfr-claude-code claude
//
// `claude` is Claude Code where Anthropic's installer leaves it, in the
// row's `~/.local/bin`; the driver holds the program's install, update and
// version commands, how it says its account, its login and its floor
// (program). On a terminal it runs that command in its place, so the person
// signs in to Claude Code on the same row. Otherwise its one host, the home's
// programs (crates/opus/src/programs/brain), speaks the brain wire to it over the `run` session's standard input and
// output (contracts/vectors/brain_wire.json, its "comment"; internal/brainwire
// serves it, as it does for every brain driver).
//
// Its sessions are Anthropic's TypeScript Agent SDK's, whose calls a bridge
// makes in the image's Node (sdk/bridge.mjs). The one Claude Code the SDK is
// given is the person's own, by its absolute path, in the row's home under the
// person's own sign-in: neither the driver nor the bridge reads or logs a
// token, a key or a login, and all the driver sets is where Claude Code asks
// Anthropic with a key the person gave it that never comes here (keyEnv). A bridge serves one session, and a listing and
// a removal beside it each have one of their own.
//
// A start's tools are one MCP stdio server, `cyfr-stub`, on the driver's own
// socket (internal/toolsock), set under a name no server of the person's
// takes (serverFor) and allowed by that name, since CYFR's gate decides its
// calls (allowCYFRsServer). Nothing else is allowed: what Claude Code asks its
// person, for a tool of its own, by a form or in a question, is carried to the
// holder as a question and answered by its reply alone (questions.go); one
// the wire cannot carry ends the turn `asked`. What it runs without asking is
// shown by name. A subagent's messages are none of the member's: only the call
// that started it is shown.
//
// Which post a result answers is the result's own naming of the posts' uuids,
// which `idle` passes on. A turn's error is typed by the fields the SDK types
// (failure), its usage by the running total each result carries (ledger).
//
// The driver ends when its input ends (the session is closed), when the
// session's bridge ends but after `gone`, and on a hangup or a TERM, each time
// closing the bridge and all it started first: it interrupts a turn under way
// and closes the query.
package main

import (
	"errors"
	"os"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/drivers"
	"github.com/cyfr/locus/keeper/internal/drivers/keyrelay"
)

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(command []string) int {
	return brainwire.Main(driverName, program, command, newDriver)
}

// sdk is Anthropic's TypeScript SDK, which the bridge speaks to Claude Code
// through, at the version cmd/cyfr-claude-code/sdk pins.
var sdk = brainwire.Beside{
	Name:  "@anthropic-ai/claude-agent-sdk",
	Pin:   "/opt/cyfr/lib/claude-code",
	Dir:   ".local/share/cyfr/claude-code",
	Floor: [3]int{0, 3, 353},
}

// program is Claude Code as Anthropic's installer installs it and its own
// updater updates it, and the oldest version this driver was proved against.
var program = brainwire.Program{
	Title:        drivers.Named(driverName).Title,
	Word:         drivers.Named(driverName).Program,
	Install:      "curl -fsSL https://claude.ai/install.sh | bash",
	Update:       []string{"update"},
	VersionWords: []string{"--version"},
	VersionLine:  "%s (Claude Code)",
	Floor:        [3]int{2, 1, 318},
	Beside:       &sdk,
	// Seen in Claude Code 2.1.353: a claude.ai page, opened on any machine,
	// and the code it shows pasted into the terminal.
	SignIn:  []string{"auth", "login"},
	Account: account,
	KeyEnv:  keyEnv,
}

// keyEnv has Claude Code ask Anthropic at the driver, by the variables its
// authentication page documents for a gateway. The token goes before any
// sign-in its folder keeps, and before a key: that one is set to nothing.
func keyEnv(keys []keyrelay.Key) ([]string, error) {
	if len(keys) != 1 || keys[0].Provider != "anthropic" {
		return nil, errors.New("Claude Code asks Anthropic alone with a key")
	}
	return []string{"ANTHROPIC_BASE_URL=" + keys[0].Base, "ANTHROPIC_AUTH_TOKEN=" + keys[0].Token, "ANTHROPIC_API_KEY="}, nil
}
