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

// The programs each ACP profile drives, the stand-in speaking as each: its
// environment, the version it names by default, and one below its floor.
var programCases = []struct {
	p              *profile
	env            string
	version, below string
}{
	{antigravity, "", "1.5.16", "1.5.15"},
	{opencode, "FAKE_OPENCODE", "2.4.1", "2.4.0"},
	{cursor, "FAKE_CURSOR", "2026.11.22-e9042b2", "2026.11.21-0000000"},
}

// startProgram runs the driver of `p` bound to its program, the stand-in
// its row's command, as Main binds it.
func startProgram(t *testing.T, p *profile, env string) *wireSession {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("GEMINI_HOME", "")
	t.Setenv("CURSOR_CONFIG_DIR", "")
	t.Setenv("XDG_CONFIG_HOME", "")
	t.Setenv(fakeEnv, "1")
	if env != "" {
		t.Setenv(env, "1")
	}
	return startDriverWith(t, p, home, func(d *driver) { d.c.Runs(programOf(p), []string{os.Args[0]}, home) })
}

// Each program is held to its driver's floor, read from its own words
// before the driver runs it: at the floor a start names the version, below
// it a start ends outdated and a listing is refused with the floor's words.
func TestEachProgramIsHeldToItsDriversFloor(t *testing.T) {
	for _, c := range programCases {
		t.Run(c.p.title, func(t *testing.T) {
			s := startProgram(t, c.p, c.env)
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, filesTool))
			if e := s.expect("started"); e["version"] != c.version {
				t.Fatalf("started names %s: %v", c.version, e)
			}
			s.end()

			t.Setenv("FAKE_VERSION", c.below)
			s = startProgram(t, c.p, c.env)
			s.expect("hello")
			s.send(map[string]any{"t": "models", "id": "mdl_1"})
			words := c.p.title + " " + c.below + " is older than "
			if e := s.expect("refused"); !strings.HasPrefix(e["reason"].(string), words) ||
				!strings.HasSuffix(e["reason"].(string), ", the first CYFR drives; update it on the Programs page.") {
				t.Fatalf("the listing is refused with the floor's words: %v", e)
			}
			s.end()

			s = startProgram(t, c.p, c.env)
			s.expect("hello")
			s.send(startCommand("", map[string]any{}, filesTool))
			if status := s.exit(); status != 1 || s.why() != "outdated" || strings.Contains(s.output(), `"started"`) {
				t.Fatalf("the start ends outdated: %d %s", status, s.output())
			}
		})
	}
}

// An ACP kind reads as the wire's kind of what a run does.
func TestAnACPKindReadsAsTheWiresKind(t *testing.T) {
	for kind, want := range map[string]string{
		"read": brainwire.KindRead, "edit": brainwire.KindEdit, "delete": brainwire.KindEdit, "move": brainwire.KindEdit,
		"search": brainwire.KindSearch, "execute": brainwire.KindRun, "fetch": brainwire.KindFetch,
		"think": brainwire.KindOther, "switch_mode": brainwire.KindOther, "other": brainwire.KindOther, "": brainwire.KindOther,
	} {
		if got := ownKind(&ownCall{name: kind, kind: kind}); got != want {
			t.Errorf("%q reads %q, not %q", kind, got, want)
		}
	}
	if got := ownKind(&ownCall{name: "mcp:github/search", kind: "execute"}); got != brainwire.KindOther {
		t.Errorf("an MCP call is other: %q", got)
	}
}
