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
// version commands and its floor (program). On a terminal it runs the
// harness's command in its place, once that installer has installed a
// missing `claude`, so the person signs in to Claude Code on the same row. Otherwise its one
// host, Opus.Brain, speaks the brain wire to it over the `run` session's
// standard input and output (tests/fixtures/brain_wire.json, its
// "comment"; internal/brainwire serves it, as it does for every brain
// driver), and it speaks Claude Code's own stream-json protocol, with
// control requests, to the harness it starts (harness.go). It writes
// nothing to its output but the wire's lines, and nothing of the
// harness's standard error or its folder reaches them, nor of its account
// but the plan word, nor of its sign-in but the page its own login names
// when CYFR signs it in (brainwire's signin.go): the harness's errors are
// said in the driver's own words, but for the last words a refused update,
// install or check carries (brainwire's program.go and signin.go).
//
// It says `hello` first, naming the wire's version and its boot, fresh
// for each process. A `start` starts the harness for a new session under
// an id the driver draws, or resuming the session it names; the harness's
// answer to `initialize` answers `started`, and a harness that holds no
// transcript of the session named says so and ends, which answers
// `gone`. A start's tools are not read: each `work` sets CYFR's tools on
// the stub (`mcp_set_servers`), a `post` writes a user line under a uuid
// derived from the post's id, an `answer` allows the ask it names with
// CYFR's answer in its input; each is `accepted` once the harness's input
// took it. A start runs the harness in the access it names, one of those
// `models` lists (accessChoices: Default mode, the harness's default
// permission mode), or in the first when it names none; a start naming
// another ends the driver before anything runs. The harness's own tools
// run in its box: their asks are allowed and they are shown by name, each
// run under its tool use's id with what its input runs, all but its own
// question (`AskUserQuestion`), which is declined with
// `brainwire.QuestionsDeclined`, so the model asks in its reply. A
// subagent's lines (`parent_tool_use_id`) are none of the member's: only
// the Task call that started it is shown.
// The driver keeps no account of calls: which post a result answers is
// the result's own naming of the posts' uuids, which `idle` passes on.
// A turn's error is said at its result, typed by what the result says
// (driver.go's failure). A start, and a work's setting of CYFR's tools,
// that the harness does not answer within answerWait end: the start ends
// the driver, the work is refused. Its close closes the harness's input,
// asks it to end with a TERM at 2 s and kills it at 5 s.
//
// The driver ends when its input ends (the session is closed), when the
// harness ends but after `gone`, with the harness's status, and on a
// hangup or a TERM, each time closing the harness first.
package main

import (
	"os"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

func main() {
	os.Exit(run(os.Args[1:]))
}

func run(command []string) int {
	return brainwire.Main(driverName, program, command, newDriver)
}

// program is Claude Code as Anthropic's installer installs it and its own
// updater updates it, and the oldest version this driver was proved
// against, 2.1.318 (harness.go).
var program = brainwire.Program{
	Title:        "Claude Code",
	Word:         "claude",
	Install:      "curl -fsSL https://claude.ai/install.sh | bash",
	Update:       "claude update",
	VersionWords: []string{"--version"},
	Floor:        [3]int{2, 1, 318},
	// Seen in Claude Code 2.1.339 with no terminal: a claude.ai page, and
	// the code it shows read on its input.
	SignIn: brainwire.SignIn{Words: []string{"auth", "login"}, Way: brainwire.WayLinkCode, Hosts: []string{"claude.ai"}},
	Check:  []string{"-p", "--no-session-persistence", brainwire.CheckMessage},
}
