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
// characters in it is no version, so a listing's refusal carries none of
// them.
func TestAVersionsTerminalSequencesStayOffTheWire(t *testing.T) {
	t.Setenv("FAKE_VERSION", "2.1.317\x1b[31m-red\x1b[0m\x07")
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "m1"})
	if e := s.expect("refused"); e["reason"] != "Claude Code named no version CYFR reads; CYFR drives 2.1.318 or later." {
		t.Fatalf("the listing is refused as naming no version: %q", e["reason"])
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

// claudeStandIn puts at the row's `claude` a stand-in that names its
// version, answers any other words with `says` and `status`, and keeps
// each run's words, one a line, in `$HOME/asked`.
func claudeStandIn(t *testing.T, says string, status int) *wireSession {
	t.Helper()
	home := t.TempDir()
	bin := filepath.Join(home, ".local", "bin")
	if err := os.MkdirAll(bin, 0o755); err != nil {
		t.Fatal(err)
	}
	script := fmt.Sprintf("#!/bin/sh\nfor w; do printf '[%%s]' \"$w\"; done >> \"$HOME/asked\"; echo >> \"$HOME/asked\"\n"+
		"[ \"$1\" = --version ] && echo '2.1.353 (Claude Code)' && exit 0\ncat \"$HOME/says\"\nexit %d\n", status)
	if err := errors.Join(os.WriteFile(filepath.Join(bin, "claude"), []byte(script), 0o755), os.WriteFile(filepath.Join(home, "says"), []byte(says), 0o600)); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", home)
	t.Setenv("PATH", bin+":/usr/bin:/bin")
	s := startDriverWith(t, home, []string{"claude"}, func(c *brainwire.Conn) { c.Runs(program, []string{"claude"}, home) })
	s.expect("hello")
	return s
}

func asked(t *testing.T, s *wireSession) string {
	t.Helper()
	words, _ := os.ReadFile(filepath.Join(s.home, "asked"))
	return string(words)
}

// What a status says of the account is `claude auth status`'s JSON and its
// exit together, asked with no message; an answer that is neither leaves it
// out.
func TestAStatusSaysWhatClaudesAuthStatusSays(t *testing.T) {
	// Claude Code 2.1.353's own answers, in an empty folder, and there with
	// a made-up ANTHROPIC_API_KEY.
	const out = `{
  "loggedIn": false,
  "authMethod": "none",
  "apiProvider": "firstParty",
  "analyticsDisabled": false,
  "projectsDirectory": "/h/.claude/projects",
  "configDirectory": "/h/.claude",
  "loginExpiresAt": null,
  "consoleProfileSignInOffered": true,
  "consoleProfileSignInFirst": true
}
`
	const key = `{
  "loggedIn": true,
  "authMethod": "api_key",
  "apiProvider": "firstParty",
  "analyticsDisabled": false,
  "projectsDirectory": "/h/.claude/projects",
  "configDirectory": "/h/.claude",
  "loginExpiresAt": null,
  "consoleProfileSignInOffered": true,
  "apiKeySource": "ANTHROPIC_API_KEY"
}
`
	for _, c := range []struct {
		says    string
		status  int
		account any
	}{
		{out, 1, "signed_out"},
		{key, 0, "key"},
		{`{"loggedIn":true,"authMethod":"claude.ai","email":"FAKE-CANARY@example.invalid"}`, 0, "signed_in"},
		{`{"loggedIn":true,"authMethod":"oauth_token"}`, 0, "signed_in"},
		{`{"loggedIn":true,"authMethod":"api_key_helper"}`, 0, "key"},
		{`{"loggedIn":true,"authMethod":"third_party"}`, 0, "key"},
		{`{"loggedIn":true,"authMethod":"something_new"}`, 0, "unknown"},
		// Its JSON and its exit disagree.
		{`{"loggedIn":false,"authMethod":"none"}`, 0, "unknown"},
		// It names a method and says it is not signed in.
		{`{"loggedIn":false,"authMethod":"claude.ai"}`, 1, "unknown"},
		{`{"loggedIn":true,"authMethod":"claude.ai"}`, 1, "unknown"},
		// No answer: whatever its words say.
		{"Not logged in", 1, nil},
		{"You are logged in", 0, nil},
		{"", 0, nil},
		{out, 2, nil},
	} {
		t.Run(fmt.Sprint(c.account, c.status), func(t *testing.T) {
			s := claudeStandIn(t, c.says, c.status)
			s.send(map[string]any{"t": "status", "id": "s1"})
			if e := s.expect("status"); e["program"] != "available" || e["version"] != "2.1.353" || e["account"] != c.account || e["plan"] != nil {
				t.Fatalf("%q and %d: %v, not %v", c.says, c.status, e, c.account)
			}
			if got := asked(t, s); got != "[--version]\n[auth][status]\n" {
				t.Fatalf("nothing else is run: %q", got)
			}
			if strings.Contains(s.output(), "FAKE-CANARY") {
				t.Fatal("nothing else of the account reaches the wire")
			}
		})
	}
}

// A check is one message with no tool, no server and no session kept, ready
// only on a result that is no error and holds text.
func TestACheckIsReadyOnlyOnAResultThatHoldsText(t *testing.T) {
	const kind = "Claude Code did not answer CYFR's check: "
	for _, c := range []struct {
		says   string
		status int
		reason any
	}{
		{`{"type":"result","subtype":"success","is_error":false,"result":"OK"}`, 0, nil},
		{`{"type":"result","subtype":"success","is_error":false,"result":""}`, 0, kind + "its answer was empty"},
		{"", 0, kind + "it gave no result, and status 0"},
		{"OK", 0, kind + "it gave no result, and status 0"},
		// Claude Code 2.1.353's own, signed out: `subtype` success, in error.
		{`{"duration_api_ms":0,"stop_reason":"stop_sequence","total_cost_usd":0,"terminal_reason":"api_error","is_error":true,"num_turns":1,"subtype":"success","api_error_status":null,"api_error":"no_credential","result":"Not logged in · Please run /login","type":"result"}`, 1,
			kind + "Not logged in · Please run /login"},
		{`{"type":"result","is_error":true,"result":""}`, 1, kind + "it ended with an error, and status 1"},
	} {
		s := claudeStandIn(t, c.says, c.status)
		s.send(map[string]any{"t": "check", "id": "k1"})
		if e := s.next(); (e["t"] == "ready") != (c.reason == nil) || e["reason"] != c.reason {
			t.Errorf("%q: %v, not %v", c.says, e, c.reason)
		}
		if got := asked(t, s); got != "[--version]\n[-p][--output-format][json][--no-session-persistence][--tools][][--strict-mcp-config]["+brainwire.CheckMessage+"]\n" {
			t.Errorf("one message, its tools off: %q", got)
		}
		s.end()
	}
}
