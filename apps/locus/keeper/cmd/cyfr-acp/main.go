// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

// Command cyfr-acp drives a program that speaks the Agent Client Protocol
// (ACP, version 1) as a brain of CYFR's. It is built once and installed
// under one name for each program, the name it runs under picking the
// program's profile (profile.go): `cyfr-antigravity` for Antigravity's CLI,
// `cyfr-opencode` for OpenCode's, `cyfr-cursor` for Cursor's agent.
// It is the start of a `driven` program row's command, before the
// program's own:
//
//	cyfr-antigravity agy
//
// The program is where its vendor's installer leaves it, a word on PATH or
// a path in the row's folder beginning with `~/` (OpenCode's); the profile
// holds the program's install, update and version commands, how it says its
// account, and its floor. On a terminal it runs the program's command in its
// place, so the person signs the program in on the same row, and installs
// nothing there. Otherwise its one host,
// Opus.Brain, speaks the brain wire to it over the `run` session's standard
// input and output (tests/fixtures/brain_wire.json, its "comment";
// internal/brainwire serves it), and it speaks ACP to the program it
// starts, the command followed by the profile's words (`acp`). It writes
// nothing to its output but the wire's lines, and nothing of the program's
// standard error, its folder, its account or its tier reaches them: the
// program's errors are said in the driver's own words.
//
// Everything it asks is ACP the program advertises, or a command the
// program's own pages document; it reads no file of the program's, nothing
// the program prints for a person, and no status from words.
//
// CYFR's tools reach the program through CYFR's own MCP server, the stub
// (`cyfr-stub --socket <name>`), named in every session of a start with
// tools, under a name that leaves the person's servers theirs (session.go).
// The stub asks the driver's tool socket (internal/toolsock) for the start's
// tools and passes each call to it; the driver shows each call as an `ask`,
// holds it, and its `answer` is the call's result, so every call of CYFR's
// tools passes CYFR's gate whatever the program's own permission mode. A
// start answers `started` only once the stub has listed the tools. What the
// program asks the person in a turn, a permission or a form, goes to the
// person as a `question` and their `reply` is its answer (question.go): the
// driver answers none itself but the program's prompt for a call of CYFR's
// own server (settleOwnServer). One the wire cannot carry, or one outside a
// turn, ends the session `asked`; one asked during `models`, `check` or
// `forget` is cancelled and the command refused. The program's own tools are
// shown as `own` (own.go), each run under its tool call's id with what its
// input runs and the diffs its end shows. Its message chunks are said whole
// under the message id it gives them; where it gives none, the turn's words
// are one message, and what it says after a tool call starts begins a
// paragraph. A call of CYFR's says the message under way before it is asked,
// since what the call does is stored at once, and the words after it are a
// message of their own (driver.go's saidBeforeCall).
//
// A `start` makes a new session, or goes on with the one it names by a
// resume, a load where that fails, and after both the program's listing of
// its sessions: only its own word that there is none of that name, or a
// listing read to its end without it, is `gone`, and anything less ends the
// driver `uncertain`. The start's model, effort and access are the session's
// config options, and its instructions go where the program documents a
// place for them (driver.go's instruct), handed at every start; a program
// with none is given no work that carries some. A `post` is a prompt
// carrying the post's uuid in its `_meta`, since an ACP prompt takes no id
// of the client's; a post while a prompt runs is a second prompt where the
// program steers with one, `accepted` once the program has answered the
// earlier, and otherwise `later`, so the driver holds no post. While a call
// of CYFR's tools is held it is `later` on every profile, and nothing is
// written: the holder writes one command at a time, so a steer's
// confirmation that waited on the program, itself waiting on the ask's
// answer, would wait forever. The native turn's `idle` names every post its
// prompts carried. A load's replay is never passed on, so `held` names none.
//
// `models`, `check` and `forget` each run a process of their own beside the
// loop (session.go), which the driver's end ends.
//
// Stop is the session's close: a prompt running is cancelled in ACP's way
// and awaited, the session closed where the program closes one, each within
// a bound, then the program's input closes, a TERM follows at 2 s and a kill
// at 5 s (brainwire's Process.Stop). The driver ends when its input ends,
// when the program ends, with its status, and on a hangup or a TERM, each
// time closing the program first.
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

func main() {
	os.Exit(run(filepath.Base(os.Args[0]), os.Args[1:]))
}

// run serves the wire as the profile `name` names, or says how the driver
// is run when it names none.
func run(name string, command []string) int {
	p, ok := profiles[name]
	if !ok {
		names := make([]string, 0, len(profiles))
		for n := range profiles {
			names = append(names, n)
		}
		sort.Strings(names)
		return brainwire.Usage(name, fmt.Sprintf("usage: %s HARNESS [ARG]...: cyfr-acp runs under a program's name, one of %s",
			strings.Join(names, " | "), strings.Join(names, ", ")))
	}
	return brainwire.Main(p.name, programOf(p), command, func(command []string, c *brainwire.Conn, _ string) brainwire.Driver {
		return newDriver(p, command, c)
	})
}
