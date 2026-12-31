// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

// Command cyfr-codex drives OpenAI Codex as a brain of CYFR's. It is the
// start of a `driven` program row's command, before the harness's own:
//
//	cyfr-codex codex
//
// `codex` is Codex where OpenAI's installer leaves it, in the row's
// `~/.local/bin`; the driver holds the program's install, update and
// version commands, how it says its account, and its floor (program). On a
// terminal it runs the harness's command in its place, so the person signs
// in to Codex on the same row (brainwire's SignInWord), and installs
// nothing there.
// Otherwise its one host, Opus.Brain, speaks the brain wire to it over the
// `run` session's standard input and output (contracts/vectors/brain_wire.json,
// its "comment"; internal/brainwire serves it, as it does for every brain
// driver), and it speaks Codex's own app-server protocol to the harness it
// starts, the command followed by `app-server` (codex.go). It writes
// nothing to its output but the wire's lines, and nothing of the harness's
// standard error or its folder reaches them, nor of its account but how it
// stands and the plan word: the harness's errors are said in the driver's
// own words.
//
// It says `hello` first, naming the wire's version and its boot, fresh for
// each process. A `start` starts the app-server and in it a new thread, or
// resumes the thread it names, with the start's tools as an MCP server of
// that thread alone (tools.go), and answers `started` once Codex says the
// thread holds them. A thread Codex does not resume is `gone` only when its
// own complete listing lacks it (start.go), and ends the driver `uncertain`
// otherwise. A `post` is a turn of its own (`turn/start`), or is added to
// the native turn under way (`turn/steer`), under a uuid derived from the
// post's id; it is `accepted` once Codex answers that it took it, which is
// no durable delivery, and refused `uncertain`, never written again, when
// Codex answered with a failure that does not say. A call of CYFR's tool is
// held and shown as an `ask` until its `answer`. A `forget` is its own
// `thread/delete` (forget.go), and a `models` its own listing, each in an
// app-server of its own. What Codex asks its person in a turn is
// their `question`, with Codex's own words and choices, and their `reply`
// is Codex's answer, once (questions.go); one the wire cannot carry, or
// that Codex marks experimental, ends the driver `asked`. The driver
// settles one thing itself: Codex allows CYFR's own tool server by its
// setting for that server (cyfrsToolsAllowed). A close
// interrupts a native turn under way, waits for its end and leaves the
// thread, then the harness's input closes, a TERM follows at 2 s and a kill
// at 5 s (brainwire's Process.Stop). A start runs the thread in the access
// it names, one of those `models` lists (accessChoices: Full access, no
// approvals, Codex's own sandbox off and asking for nothing), or in the
// first when it names none; a start naming another ends the driver before
// anything starts. Codex's own tools run in its box and are shown by name,
// each run under its item's id with what it runs and a patch's diff, never
// a command's output; nothing of a sub-agent's thread is passed on, only
// the session's own call of it, and a sub-agent's call of CYFR's tools is
// refused. The driver keeps no account of calls: which post a native turn
// answers is Codex's own naming of the posts' uuids in that turn, which
// `idle` passes on, and a turn's usage is the thread's total as Codex
// reports it, partial once a sub-agent works and for a resumed thread's
// first usable total, one that carries counts (the wire's "comment" says
// why).
//
// The driver ends when its input ends (the session is closed), when the
// harness ends, with the harness's status, and on a hangup or a TERM, each
// time closing the harness first.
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

// codexInstaller is OpenAI's installer: CODEX_NON_INTERACTIVE keeps it
// from asking whether to start Codex.
const codexInstaller = `sc=$(curl -fsSL https://chatgpt.com/codex/install.sh) && CODEX_NON_INTERACTIVE=1 sh -c "$sc"`

// program is Codex as OpenAI's installer installs and updates it, and the
// oldest version this driver was proved against, 0.167.0 (codex.go).
var program = brainwire.Program{
	Title:        drivers.Named(driverName).Title,
	Word:         drivers.Named(driverName).Program,
	Install:      codexInstaller,
	Update:       []string{"update"},
	VersionWords: []string{"--version"},
	VersionLine:  "codex-cli %s",
	Floor:        [3]int{0, 167, 0},
	// Its device login names a page to open on any machine and a code to
	// enter there; Codex's plain login waits on this machine's localhost,
	// which no other machine's browser reaches (0.167.0 to 0.179.0).
	SignIn:  []string{"login", "--device-auth"},
	Account: account,
	KeyEnv:  keyEnv,
}

// keyEnv sets nothing: Codex takes where it asks OpenAI from the thread's own
// configuration (threadParams), and names no token there but in the address.
func keyEnv(keys []keyrelay.Key) ([]string, error) {
	if len(keys) != 1 || keys[0].Provider != "openai" {
		return nil, errors.New("OpenAI Codex asks OpenAI alone with a key")
	}
	return nil, nil
}
