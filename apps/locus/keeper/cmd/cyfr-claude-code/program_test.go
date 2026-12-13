// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"os"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// startProgram runs the driver bound to its program, the stand-in its
// row's command, as Main binds it.
func startProgram(t *testing.T) *wireSession {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	t.Setenv("CODEX_HOME", "")
	return startDriverWith(t, home, []string{os.Args[0]}, func(c *brainwire.Conn) { c.Runs(program, []string{os.Args[0]}, home) })
}

// The program is held to the driver's floor, read from its own words
// before the driver runs it: at the floor a start names the version, below
// it a start ends outdated and a listing is refused with the floor's words.
func TestTheProgramIsHeldToTheDriversFloor(t *testing.T) {
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	if e := s.expect("started"); e["version"] != "2.1.318" {
		t.Fatalf("started names 2.1.318: %v", e)
	}
	s.end()

	t.Setenv("FAKE_VERSION", "2.1.317")
	s = startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("refused"); e["reason"] != "Claude Code 2.1.317 is older than 2.1.318, the first CYFR drives; update it on the Programs page." {
		t.Fatalf("the listing is refused with the floor's words: %v", e)
	}
	s.end()

	s = startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	if status := s.exit(); status != 1 || s.why() != "outdated" || strings.Contains(s.output(), `"started"`) {
		t.Fatalf("the start ends outdated: %d %s", status, s.output())
	}
}

// A version the program names with a terminal's sequences and control
// characters in it is read without them, so a listing's refusal carries
// its words and none of them.
func TestAVersionsTerminalSequencesStayOffTheWire(t *testing.T) {
	t.Setenv("FAKE_VERSION", "2.1.317\x1b[31m-red\x1b[0m\x07")
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("refused"); e["reason"] != "Claude Code 2.1.317-red is older than 2.1.318, the first CYFR drives; update it on the Programs page." {
		t.Fatalf("the listing is refused with the version's words alone: %q", e["reason"])
	}
	s.end()
}

// The program's own tools read as the wire's kinds: one that runs a
// command as run, and one the driver does not know as other.
func TestTheProgramsToolsReadAsTheWiresKinds(t *testing.T) {
	if ownKind("Bash") != brainwire.KindRun || ownKind("SomethingNew") != brainwire.KindOther {
		t.Fatalf("Bash is run and an unknown tool other: %q %q", ownKind("Bash"), ownKind("SomethingNew"))
	}
}

// Each of Claude Code's own tools reads as its kind.
func TestEachOfClaudeCodesToolsReadsAsItsKind(t *testing.T) {
	for tool, kind := range map[string]string{"Read": brainwire.KindRead, "Edit": brainwire.KindEdit, "Write": brainwire.KindEdit,
		"Grep": brainwire.KindSearch, "Glob": brainwire.KindSearch, "WebFetch": brainwire.KindFetch, "WebSearch": brainwire.KindFetch,
		"Task": brainwire.KindOther, "mcp__github__search": brainwire.KindOther} {
		if got := ownKind(tool); got != kind {
			t.Errorf("%s reads %q, not %q", tool, got, kind)
		}
	}
}
