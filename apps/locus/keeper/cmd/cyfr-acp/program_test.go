// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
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
			words, next := c.p.title+" "+c.below+" is older than ", "; update it on the Programs page."
			if c.p == cursor {
				next = "."
			}
			if e := s.expect("refused"); !strings.HasPrefix(e["reason"].(string), words) ||
				!strings.HasSuffix(e["reason"].(string), ", the first CYFR drives"+next) {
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

// A version the program names with a terminal's sequences and control
// characters in it is no version, so a listing's refusal carries none of
// them.
func TestAVersionsTerminalSequencesStayOffTheWire(t *testing.T) {
	t.Setenv("FAKE_VERSION", "1.5.15\x1b[31m-red\x1b[0m\x07")
	s := startProgram(t, antigravity, "")
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	if e := s.expect("refused"); e["reason"] != "Antigravity named no version CYFR reads; CYFR drives 1.5.16 or later." {
		t.Fatalf("the listing is refused as naming no version: %q", e["reason"])
	}
	s.end()
}

// Cursor's login runs with NO_OPEN_BROWSER, as the check of its sign-in
// recorded, and names its page; OpenCode signs in on its terminal alone.
func TestCursorsLoginOpensNoBrowserAndOpenCodeOffersNoSignIn(t *testing.T) {
	s := startProgram(t, cursor, "FAKE_CURSOR")
	s.expect("hello")
	s.send(map[string]any{"t": "sign_in", "id": "sgn_1"})
	if e := s.expect("signing_in"); e["way"] != "link" || e["link"] != "https://cursor.com/loginDeepControl?uuid=u1&mode=login" {
		t.Fatalf("Cursor's page is answered: %v", e)
	}
	s.end()
	if log, _ := os.ReadFile(filepath.Join(os.Getenv("HOME"), "fake-acp.log")); !strings.Contains(string(log), "login NO_OPEN_BROWSER=1\n") {
		t.Fatalf("Cursor's login ran with NO_OPEN_BROWSER: %q", log)
	}

	s = startProgram(t, opencode, "FAKE_OPENCODE")
	s.expect("hello")
	s.send(map[string]any{"t": "sign_in", "id": "sgn_2"})
	if e := s.expect("refused"); e["reason"] != "OpenCode signs in only on its own terminal; open it on the Programs page." {
		t.Fatalf("OpenCode offers no sign-in: %v", e)
	}
	s.end()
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

// commandStandIn puts at the program's word a stand-in that names its
// version, answers any other words with `says` and `status`, and keeps each
// run's words in `$HOME/asked`.
func commandStandIn(t *testing.T, p *profile, version, says string, status int) *wireSession {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	word := brainwire.HomeWord(p.program.Word, home)
	if !strings.Contains(word, "/") {
		word = filepath.Join(home, ".local", "bin", word)
	}
	t.Setenv("PATH", filepath.Dir(word)+":/usr/bin:/bin")
	script := fmt.Sprintf("#!/bin/sh\necho \"$*\" >> \"$HOME/asked\"\n[ \"$1\" = --version ] && echo '%s' && exit 0\ncat \"$HOME/says\"\nexit %d\n", version, status)
	if err := errors.Join(os.MkdirAll(filepath.Dir(word), 0o755), os.WriteFile(word, []byte(script), 0o755), os.WriteFile(filepath.Join(home, "says"), []byte(says), 0o600)); err != nil {
		t.Fatal(err)
	}
	s := startDriverWith(t, p, home, func(d *driver) { d.c.Runs(programOf(p), []string{p.program.Word}, home) })
	s.expect("hello")
	return s
}

func status(s *wireSession) map[string]any {
	s.t.Helper()
	s.send(map[string]any{"t": "status", "id": "s1"})
	return s.expect("status")
}

func askedOf(s *wireSession) string {
	words, _ := os.ReadFile(filepath.Join(s.home, "asked"))
	return string(words)
}

// Antigravity's account is `agy login --status`'s exit, whatever it prints,
// from the version that has it; an earlier one cannot tell, unasked.
func TestAntigravitysAccountIsItsLoginStatusesExit(t *testing.T) {
	for _, c := range []struct {
		version, says string
		status        int
		account       any
		asked         string
	}{
		{"1.6.1", "", 0, "signed_in", "--version\nlogin --status\n"},
		{"1.6.1", "Error: not signed in; run 'agy login' to sign in\n", 0, "signed_in", "--version\nlogin --status\n"},
		{"1.5.28", "Signed in\n", 1, "signed_out", "--version\nlogin --status\n"},
		{"1.6.1", "", 2, nil, "--version\nlogin --status\n"},
		{"1.5.27", "", 0, "unknown", "--version\n"},
	} {
		s := commandStandIn(t, antigravity, c.version, c.says, c.status)
		if e := status(s); e["account"] != c.account || e["version"] != c.version || fmt.Sprint(e["offers"]) != "[update]" {
			t.Errorf("%s ending %d: %v, not %v", c.version, c.status, e, c.account)
		}
		if got := askedOf(s); got != c.asked {
			t.Errorf("%s was asked %q, not %q", c.version, got, c.asked)
		}
		s.end()
	}
}

// OpenCode's account is the connections it lists: any is a key set up, by
// its provider, and none says nothing, since its free models need none.
func TestOpenCodesAccountIsTheConnectionsItLists(t *testing.T) {
	// OpenCode 2.6.6's own answers, with nothing set up and with a made-up
	// OPENAI_API_KEY.
	const key = `[
  {
    "id": "openai",
    "name": "OpenAI",
    "connections": [
      {
        "type": "env",
        "name": "OPENAI_API_KEY"
      }
    ]
  }
]
`
	for _, c := range []struct {
		says        string
		status      int
		account     any
		connections string
	}{
		{"[]\n", 0, "unknown", "<nil>"},
		{key, 0, "key", "[OpenAI]"},
		{`[{"id":"a","name":"A","connections":[]}]`, 0, "unknown", "<nil>"},
		{"No authenticated integrations\n", 0, nil, "<nil>"},
		{key, 1, nil, "<nil>"},
		{"", 0, nil, "<nil>"},
	} {
		s := commandStandIn(t, opencode, "opencode v2.6.6", c.says, c.status)
		if e := status(s); e["account"] != c.account || fmt.Sprint(e["connections"]) != c.connections || e["version"] != "2.6.6" {
			t.Errorf("%q ending %d: %v, not %v of %s", c.says, c.status, e, c.account, c.connections)
		}
		if got := askedOf(s); got != "--version\nauth list --format json --standalone\n" {
			t.Errorf("OpenCode was asked %q", got)
		}
		s.end()
	}
}

// Cursor's account is ACP's `auth/status` where it says it has one, and
// otherwise it cannot tell; no session is made for it, and neither an
// update nor a check is offered.
func TestCursorsAccountIsItsAuthStatusWhereItHasOne(t *testing.T) {
	for state, account := range map[string]any{
		"": "unknown", `{"state":"authenticated"}`: "signed_in", `{"state":"unauthenticated"}`: "signed_out",
		`{"state":"not_required"}`: "not_needed", `{"state":"unknown"}`: "unknown", `{"state":"another"}`: "unknown",
	} {
		t.Setenv("FAKE_AUTH_STATUS", state)
		s := startProgram(t, cursor, "FAKE_CURSOR")
		s.expect("hello")
		if e := status(s); e["account"] != account || fmt.Sprint(e["offers"]) != "[]" {
			t.Errorf("%s: %v, not %v", state, e, account)
		}
		if made, _ := os.ReadDir(filepath.Join(s.home, ".cursor", "acp-sessions")); len(made) != 0 {
			t.Errorf("%s: a status made a session: %v", state, made)
		}
		s.end()
	}
}

// OpenCode's check is one prompt in a session of its own, its tools denied,
// ready only on a turn that ended having said something, and the session is
// gone after whichever way.
func TestOpenCodesCheckIsOnePromptInASessionItDeletes(t *testing.T) {
	const kind = "OpenCode did not answer CYFR's check: "
	for words, reason := range map[string]any{
		"":             nil,
		"silent":       kind + "its answer was empty",
		"stop:refusal": kind + "its turn did not end",
		"free-limit":   kind + "Internal error: Free usage limit reached. Connect a provider or subscribe to OpenCode Go to keep going, or switch models.",
	} {
		t.Setenv("FAKE_CHECK", words)
		s := startProgram(t, opencode, "FAKE_OPENCODE")
		s.expect("hello")
		s.send(map[string]any{"t": "check", "id": "k1"})
		if e := s.next(); (e["t"] == "ready") != (reason == nil) || e["reason"] != reason {
			t.Errorf("%q: %v, not %v", words, e, reason)
		}
		if store := strings.TrimSpace(openCodeStore(s.home)); store != "" {
			t.Errorf("%q: the check's session is left: %q", words, store)
		}
		if left, _ := os.ReadDir(filepath.Join(s.home, listingRecords)); len(left) != 0 {
			t.Errorf("%q: its record is left: %v", words, left)
		}
		s.end()
	}
}
