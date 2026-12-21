// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"cmp"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// checkedWith is what a fresh driver answers a check of `model` ("" for
// Codex's own default), and its home.
func checkedWith(t *testing.T, model string, set ...func(*brainwire.Conn)) (map[string]any, *wireSession) {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("CODEX_HOME", "")
	t.Setenv(fakeEnv, "1")
	s := startDriverWith(t, home, []string{os.Args[0]}, set...)
	s.expect("hello")
	command := map[string]any{"t": "check", "id": "c1"}
	if model != "" {
		command["model"] = model
	}
	s.send(command)
	answer := s.next()
	if answer["id"] != "c1" {
		t.Fatalf("the check is answered by its id: %v", answer)
	}
	s.end()
	return answer, s
}

// A check passes on a completed turn that answered something, in a thread
// Codex does not keep, read-only and never asking, with the person's own
// servers and every switch of Codex's off: the fake starts no such thread
// otherwise (narrowed). The model asked is the one Codex is given, and none
// where none was.
func TestACheckIsOneReadOnlyTurnOfTheModelAskedAndKeepsNothing(t *testing.T) {
	t.Setenv("FAKE_SERVERS", "mine another.one")
	for _, model := range []string{"", "fake-mini"} {
		answer, s := checkedWith(t, model)
		if answer["t"] != "ready" || len(answer) != 2 {
			t.Fatalf("%q answered: %v", model, answer)
		}
		if given, _ := os.ReadFile(filepath.Join(s.home, "checked")); string(given) != cmp.Or(model, "-")+"\n" {
			t.Fatalf("Codex is given %q, not %q", given, model)
		}
		if kept, _ := filepath.Glob(filepath.Join(s.home, ".codex", "sessions", "*", "*", "*", "*")); len(kept) != 0 {
			t.Fatalf("no thread is kept: %v", kept)
		}
		if all := asked(s.home); !slices.Contains(all, "turn/start") || slices.Contains(all, "thread/delete") {
			t.Fatalf("one turn, and nothing to delete: %v", all)
		}
	}
}

// Whatever is short of that fails the check, and says which.
func TestACheckThatDidNotPassSaysWhy(t *testing.T) {
	const ran = "OpenAI Codex ran something of its own to answer CYFR's check, so it did not pass."
	for says, reason := range map[string]string{
		"command":       ran,
		"agent":         ran,
		"another model": "OpenAI Codex did not take CYFR's check for the model chosen, but for another.",
		"rerouted":      "OpenAI Codex answered CYFR's check with another model than the one chosen.",
		"kept":          "OpenAI Codex did not take CYFR's check: it would keep its session.",
		"empty":         "OpenAI Codex answered CYFR's check with nothing.",
		"cut":           "OpenAI Codex's answer to CYFR's check was cut short.",
		"asks":          "OpenAI Codex did not answer CYFR's check: it asked the person something, which nobody answered.",
		"killed":        "OpenAI Codex did not answer CYFR's check: it ended before it answered.",
		"fail":          "OpenAI Codex reported a usage limit used up: You’ve hit your usage limit. Try again later.",
	} {
		t.Run(says, func(t *testing.T) {
			t.Setenv("FAKE_CHECK", says)
			answer, _ := checkedWith(t, "fake-sol")
			if answer["t"] != "refused" || answer["reason"] != reason || answer["why"] != nil || answer["account"] != nil {
				t.Fatalf("%v", answer)
			}
		})
	}
}

// A check Codex does not answer ends within its bound, its turn stopped and
// its app-server gone before it is said.
func TestACheckIsBounded(t *testing.T) {
	t.Setenv("FAKE_CHECK", "silent")
	answer, s := checkedWith(t, "", func(c *brainwire.Conn) { c.CheckWait = time.Second })
	if answer["reason"] != "OpenAI Codex did not answer CYFR's check: "+brainwire.ErrUnanswered.Error()+"." {
		t.Fatalf("%v", answer)
	}
	if all := asked(s.home); all[len(all)-1] != "turn/interrupt" {
		t.Fatalf("its turn is stopped: %v", all)
	}
	if whole := checkWait + 5*time.Second; whole >= brainwire.CheckWait {
		t.Fatalf("the check and its close fit the wire's bound: %s", whole)
	}
}

// Signed out, by Codex's own account answer, a check sends nothing and
// says so.
func TestACheckSignedOutSendsNothing(t *testing.T) {
	t.Setenv("FAKE_SIGNED_OUT", "1")
	answer, s := checkedWith(t, "")
	if answer["account"] != "signed_out" || answer["reason"] != signedOutSentence {
		t.Fatalf("%v", answer)
	}
	if slices.Contains(asked(s.home), "thread/start") {
		t.Fatal("no thread was started")
	}
}

// A status offers the check, with no message sent.
func TestAStatusOffersTheCheck(t *testing.T) {
	s := startProgram(t)
	s.expect("hello")
	s.send(map[string]any{"t": "status", "id": "s1"})
	if e := s.expect("status"); !slices.Contains(e["offers"].([]any), any("check")) {
		t.Fatalf("%v", e)
	}
	if strings.Contains(strings.Join(asked(s.home), " "), "turn/start") {
		t.Fatal("a status sends no message")
	}
}
