// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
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

// restless reads a waiting program's end, with nothing written before it.
func restless(s *wireSession) {
	s.t.Helper()
	if e := s.expect("ending"); e["why"] != "restless" {
		s.t.Fatalf("a program that does something while it waits ends for that: %v", e)
	}
	if s.exit() != 1 || !strings.Contains(s.stderr.String(), "waits for its next work and ") {
		s.t.Fatalf("its driver says what it did: %s", s.stderr.String())
	}
}

// A program that waits takes the next work in the process and the session it
// has, and what it says beside its turns is no work of its own.
func TestAWaitingProgramTakesTheNextWork(t *testing.T) {
	s := startDriver(t)
	startFresh(s, map[string]any{})
	for i, words := range []string{"is noticed", "own", "hello"} {
		id := string(rune('a' + i))
		given(s, "wrk_"+id, "trn_"+id)
		postOf(s, "stp_"+id, "trn_"+id, words)
		if idle := s.until("idle"); idle[len(idle)-1]["work"] != "trn_"+id || idle[len(idle)-1]["stop"] != "end_turn" {
			t.Fatalf("the turn is its work's: %v", idle)
		}
		s.send(map[string]any{"t": "rest"})
		settled(s)
		stir(s)
	}
	settled(s)
	if n := strings.Count(s.output(), `"t":"hello"`); n != 1 {
		t.Fatalf("one process ran every turn: %d", n)
	}
}

// One that does something while it waits, or left something running, ends,
// and nothing of it is written.
func TestAWaitingProgramThatDoesSomethingEnds(t *testing.T) {
	for _, words := range []string{"stirs a turn", "stirs a subagent", "stirs a task", "stirs a call", "leaves a command", "leaves a task"} {
		t.Run(words, func(t *testing.T) {
			s := startDriver(t)
			startFresh(s, map[string]any{})
			id := "a"
			given(s, "wrk_a", "trn_a")
			postOf(s, "stp_"+id, "trn_"+id, words)
			s.until("idle")
			s.send(map[string]any{"t": "rest"})
			if strings.HasPrefix(words, "stirs") {
				settled(s)
				stir(s)
			}
			restless(s)
		})
	}
}

func given(s *wireSession, id, turn string) {
	s.t.Helper()
	s.send(map[string]any{"t": "work", "id": id, "work": turn})
	s.expect("accepted")
}

func postOf(s *wireSession, id, turn, text string) {
	s.t.Helper()
	s.send(map[string]any{"t": "post", "id": id, "work": turn, "content": []any{map[string]any{"type": "text", "text": text}}})
	s.expect("accepted")
}
