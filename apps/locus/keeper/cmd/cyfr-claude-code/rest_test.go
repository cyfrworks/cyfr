// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// settled waits until the driver has read every command before it: it holds
// no call of this id.
func settled(s *wireSession) {
	s.t.Helper()
	s.send(map[string]any{"t": "answer", "id": "none", "ask": "none", "content": "", "is_error": false})
	s.expect("refused")
}

func stir(s *wireSession) {
	s.t.Helper()
	if err := os.WriteFile(filepath.Join(s.home, "stir"), nil, 0o600); err != nil {
		s.t.Fatal(err)
	}
}

// started is a driver whose program answered `words` in the work trn_a, and
// waits.
func answeredOnce(t *testing.T, words string) *wireSession {
	t.Helper()
	s := startDriver(t)
	startFresh(s, map[string]any{})
	posted(s, "a", words)
	s.until("idle")
	return s
}

// ownWork gives the work trn_b to what the program began by itself, reads it to
// its idle and says what it said: every event of it is that work's, and it
// answers no post.
func ownWork(s *wireSession) string {
	s.t.Helper()
	s.expect("woke")
	worked(s, "b")
	got := s.until("idle")
	for _, e := range got {
		if e["t"] != "background" && e["work"] != "trn_b" {
			s.t.Fatalf("what the program began by itself is of the work it was given: %v", e)
		}
	}
	if idle := got[len(got)-1]; len(idle["answered"].([]any)) != 0 {
		s.t.Fatalf("a turn of its own answers no post: %v", idle)
	}
	return saidOf(got)
}

func worked(s *wireSession, id string) {
	s.t.Helper()
	s.send(map[string]any{"t": "work", "id": "wrk_" + id, "work": "trn_" + id})
	s.expect("accepted")
}

func posted(s *wireSession, id, words string) {
	s.t.Helper()
	worked(s, id)
	s.send(map[string]any{"t": "post", "id": "stp_" + id, "work": "trn_" + id, "content": []any{map[string]any{"type": "text", "text": words}}})
	s.expect("accepted")
}

// A program that waits takes the next work in the process and the session it
// has, and what it says beside its turns begins none.
func TestAWaitingProgramTakesTheNextWork(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	for i, words := range []string{"is noticed", "own", "hello"} {
		id := string(rune('a' + i))
		posted(s, id, words)
		if idle := s.until("idle"); idle[len(idle)-1]["work"] != "trn_"+id || idle[len(idle)-1]["stop"] != "end_turn" {
			t.Fatalf("the turn is its work's: %v", idle)
		}
		settled(s)
		stir(s)
	}
	settled(s)
	if n := strings.Count(s.output(), `"t":"hello"`); n != 1 {
		t.Fatalf("one process ran every turn: %d", n)
	}
}

// A command it let go of is told before the idle; a helper it starts late, a
// slow tool server of the person's, is its own and never is.
func TestACommandLeftRunningIsToldAndAHelperIsNot(t *testing.T) {
	s := answeredOnce(t, "starts a helper late")
	stir(s)
	for end := time.Now().Add(10 * time.Second); ; {
		if _, err := os.Stat(filepath.Join(s.home, "helped")); err == nil {
			break
		}
		if time.Now().After(end) {
			t.Fatal("the helper did not start")
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded condition's poll
	}
	posted(s, "b", "leaves a command")
	got := s.until("idle")
	if told := ofType(got, "background"); len(told) != 1 || fmt.Sprint(told[0]["on"]) != "[sleep 30]" {
		t.Fatalf("the command alone runs on: %v", told)
	}
}

// A turn Claude Code begins by itself, a call of CYFR's in one and a question
// are its next work's, whole.
func TestWhatClaudeCodeBeginsByItselfIsItsNextWork(t *testing.T) {
	t.Run("a turn", func(t *testing.T) {
		s := answeredOnce(t, "stirs a turn")
		stir(s)
		if said := ownWork(s); said != "by itself" {
			t.Fatalf("it says its words: %q", said)
		}
	})
	t.Run("a call", func(t *testing.T) {
		s := answeredOnce(t, "stirs a call")
		stir(s)
		s.expect("woke")
		worked(s, "b")
		ask := s.expect("ask")
		if ask["work"] != "trn_b" {
			t.Fatalf("its call is the work's: %v", ask)
		}
		s.send(map[string]any{"t": "answer", "id": "ans", "ask": ask["ask"], "content": "three lines", "is_error": false})
		if said := saidOf(s.until("idle")); said != "answered three lines" {
			t.Fatalf("the call waited for its answer: %q", said)
		}
	})
	t.Run("a question", func(t *testing.T) {
		s := answeredOnce(t, "stirs a question")
		stir(s)
		s.expect("woke")
		worked(s, "b")
		if q := s.expect("question"); q["work"] != "trn_b" {
			t.Fatalf("its question is the work's: %v", q)
		}
	})
}

// order reads a work to its idle, answers each call of CYFR's tools at once, and
// says what came in the order it came.
func order(s *wireSession) string {
	s.t.Helper()
	var all []string
	for {
		e := s.next()
		t := e["t"].(string)
		switch t {
		case "ask":
			s.send(map[string]any{"t": "answer", "id": "ans_" + e["ask"].(string)[:8], "ask": e["ask"], "content": "ok", "is_error": false})
		case "written", "said", "idle":
		default:
			continue
		}
		all = append(all, t)
		if t == "idle" {
			return strings.Join(all, " ")
		}
	}
}

// What another session writes is told before anything that may follow from it, a
// call above all, whenever it comes: at rest, or in the middle of a turn, where
// Claude Code says nothing of it at the turn's end. What the session itself set
// to work, or left running, is no other.
func TestWhatAnotherSessionWroteIsToldBeforeWhatFollows(t *testing.T) {
	t.Run("at rest", func(t *testing.T) {
		s := answeredOnce(t, "stirs a message")
		stir(s)
		s.expect("woke")
		worked(s, "b")
		if got := order(s); got != "written ask said written idle" {
			t.Fatal(got)
		}
	})
	usedWithin = 300 * time.Millisecond
	for _, c := range []struct{ words, want string }{
		{"is told midway", "written ask said idle"},
		{"is told by its own", "ask said idle"},
		{"is overtaken", "written ask said idle"},
		// Nothing says what came before these two.
		{"calls unread", "written ask written ask said idle"},
	} {
		t.Run(c.words, func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			posted(s, "a", c.words)
			if got := order(s); got != c.want {
				t.Fatal(got)
			}
		})
	}
}

// Claude Code's own list names its tasks and its timers, none of them its own
// helpers, and a subagent's words past the turn begin nothing.
func TestClaudeCodesTasksAndTimersAreTold(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	posted(s, "a", "leaves a task")
	if told := ofType(s.until("idle"), "background"); len(told) != 1 || fmt.Sprint(told[0]["on"]) != "[a timer: look again watch the build]" {
		t.Fatalf("what runs on is told: %v", told)
	}
	stir(s)
	if on := s.expect("background")["on"]; fmt.Sprint(on) != "[a timer: look again]" {
		t.Fatalf("a task ended: %v", on)
	}
	if on := s.expect("background")["on"]; len(on.([]any)) != 0 {
		t.Fatalf("nothing runs on: %v", on)
	}
}

// saidOf is the last message said whole among events.
func saidOf(events []map[string]any) string {
	said := ""
	for _, e := range ofType(events, "said") {
		said = e["text"].(string)
	}
	return said
}

func ofType(events []map[string]any, t string) []map[string]any {
	var out []map[string]any
	for _, e := range events {
		if e["t"] == t {
			out = append(out, e)
		}
	}
	return out
}
