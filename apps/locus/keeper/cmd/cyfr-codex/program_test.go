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
	if e := s.expect("started"); e["version"] != "0.167.0" {
		t.Fatalf("started names 0.167.0: %v", e)
	}
	s.end()

	t.Setenv("FAKE_VERSION", "0.166.9")
	s = startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("refused"); e["reason"] != "OpenAI Codex 0.166.9 is older than 0.167.0, the first CYFR drives; update it on the Programs page." {
		t.Fatalf("the listing is refused with the floor's words: %v", e)
	}
	s.end()

	s = startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "start", "gen": 0, "config": map[string]any{}})
	if status := s.end(); status != 1 || s.why() != "outdated" || strings.Contains(s.output(), `"started"`) {
		t.Fatalf("the start ends outdated: %d %s", status, s.output())
	}
}

// The program's own tools read as the wire's kinds: one that runs a
// command as run, and one the driver does not know as other.
func TestTheProgramsToolsReadAsTheWiresKinds(t *testing.T) {
	if ownKind("commandExecution") != brainwire.KindRun || ownKind("SomethingNew") != brainwire.KindOther {
		t.Fatalf("commandExecution is run and an unknown tool other: %q %q", ownKind("commandExecution"), ownKind("SomethingNew"))
	}
}

// Each of Codex's own item types reads as its kind.
func TestEachOfCodexsItemTypesReadsAsItsKind(t *testing.T) {
	for item, kind := range map[string]string{"fileChange": brainwire.KindEdit, "webSearch": brainwire.KindFetch,
		"imageView": brainwire.KindRead, "mcpToolCall": brainwire.KindOther, subAgentCall: brainwire.KindOther} {
		if got := ownKind(item); got != kind {
			t.Errorf("%s reads %q, not %q", item, got, kind)
		}
	}
}

// A listing names the model Codex marks its default.
func TestAListingNamesCodexsDefault(t *testing.T) {
	s := startDriver(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("models"); e["default"] != "fake-sol" {
		t.Fatalf("the listing names fake-sol, the default: %v", e)
	}
}

// Codex's installer, run to install and to update, never asks on a
// terminal whether to start Codex, which the driver starts.
func TestCodexsInstallerRunsWithoutItsQuestion(t *testing.T) {
	for _, command := range []string{program.Install, program.Update} {
		if !strings.Contains(command, `CODEX_NON_INTERACTIVE=1 sh -c "$sc"`) {
			t.Fatalf("the installer runs with CODEX_NON_INTERACTIVE: %s", command)
		}
	}
}
