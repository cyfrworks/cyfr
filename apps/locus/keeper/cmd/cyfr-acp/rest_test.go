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

	"github.com/cyfr/locus/keeper/internal/brainwire"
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

func worked(s *wireSession, id string) { bind(s, "trn_"+id) }

func posted(s *wireSession, id, words string) {
	worked(s, id)
	postText(s, "stp_"+id, "trn_"+id, words)
}

// A program that waits takes the next work in the process and the session it
// has, and what it says beside its turns begins none.
func TestAWaitingProgramTakesTheNextWork(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	for i, words := range []string{"stirs a request", "own", "hello"} {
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

// soon has a work that tells no end be over in a second: longer than a busy
// host takes from giving a work to posting into it, which is quiet too.
func soon(t *testing.T) {
	brainwire.QuietWait = time.Second
	t.Cleanup(func() { brainwire.QuietWait = 30 * time.Second })
}

// Words, a tool and a question the program begins by itself are its next
// work's; ACP tells no end of such a turn, which is over once it is quiet.
func TestWhatAProgramBeginsByItselfIsItsNextWork(t *testing.T) {
	soon(t)
	for _, words := range []string{"stirs words", "stirs a tool"} {
		t.Run(words, func(t *testing.T) {
			s := answeredOnce(t, words)
			stir(s)
			if said := ownWork(s); said != "by itself" {
				t.Fatalf("it says its words: %q", said)
			}
		})
	}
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

// A post that comes as the program works by itself is that turn's prompt, and
// its answer ends the turn.
func TestAPostIntoAProgramsOwnTurnIsItsPrompt(t *testing.T) {
	s := answeredOnce(t, "stirs words")
	stir(s)
	s.expect("woke")
	worked(s, "b")
	s.expect("text")
	postText(s, "stp_b", "trn_b", "hello")
	got := s.until("idle")
	if idle := got[len(got)-1]; fmt.Sprint(idle["answered"]) != "[stp_b]" || idle["work"] != "trn_b" {
		t.Fatalf("the prompt's answer ends the turn: %v", idle)
	}
}

// OpenCode completes a background shell's call and names its process: it runs
// on until that ends, though it is the program's own child.
func TestAShellOpenCodeLeftRunningIsTold(t *testing.T) {
	s := startOpenCode(t, t.TempDir())
	freshOpenCode(s, map[string]any{})
	posted(s, "a", "leaves a shell")
	if told := ofType(s.until("idle"), "background"); len(told) != 1 || fmt.Sprint(told[0]["on"]) != "[make watch]" {
		t.Fatalf("the shell runs on by its command: %v", told)
	}
	stir(s)
	if on := s.expect("background")["on"].([]any); len(on) != 0 {
		t.Fatalf("it ended: %v", on)
	}
}

// Antigravity answers a prompt only once what it left running has ended: the
// turn is over once its answer reads as whole, what follows is the next work's,
// and each has its own part of the usage.
func TestAPromptThatStaysOpenEndsItsTurn(t *testing.T) {
	counted := func(got []map[string]any) string {
		var all []string
		for _, u := range ofType(got, "usage") {
			counts := u["models"].([]any)[0].(map[string]any)["counts"].(map[string]any)
			all = append(all, fmt.Sprint(counts["input_tokens"], " ", counts["output_tokens"]))
		}
		return strings.Join(all, ", ")
	}
	start := func(t *testing.T) *wireSession {
		s := startDriver(t)
		s.end()
		s = startDriverWith(t, antigravity, s.home, func(d *driver) { d.doneWait = 50 * time.Millisecond })
		startFresh(s, map[string]any{})
		posted(s, "a", "works on")
		got := s.until("idle")
		if told := ofType(got, "background"); len(told) != 1 || fmt.Sprint(told[0]["on"]) != "[make watch]" {
			t.Fatalf("the command runs on: %v", told)
		}
		if idle := got[len(got)-1]; fmt.Sprint(idle["answered"]) != "[stp_a]" || saidOf(got) != "It runs." || counted(got) != "40 18" {
			t.Fatalf("the answer is whole: %v", got)
		}
		return s
	}
	t.Run("and goes on by itself", func(t *testing.T) {
		s := start(t)
		stir(s)
		if on := s.expect("background")["on"].([]any); len(on) != 0 {
			t.Fatalf("the command ended: %v", on)
		}
		s.expect("woke")
		worked(s, "b")
		got := s.until("idle")
		if idle := got[len(got)-1]; idle["work"] != "trn_b" || len(idle["answered"].([]any)) != 0 || saidOf(got) != "It ended." || counted(got) != "20 9" {
			t.Fatalf("the rest is the next work's: %v", got)
		}
	})
	t.Run("and is posted to", func(t *testing.T) {
		s := start(t)
		posted(s, "b", "hello")
		stir(s)
		got := s.until("idle")
		if idle := got[len(got)-1]; idle["work"] != "trn_b" || fmt.Sprint(idle["answered"]) != "[stp_b]" {
			t.Fatalf("the next post is taken at once: %v", idle)
		}
	})
}
