// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"reflect"
	"strings"
	"testing"
)

// Cursor's profile against the stand-in answering `initialize` as
// cursor-agent 2026.12.15-99da7c2 did: a load and a listing of its sessions,
// and no resume, close, removal, instructions or embedded context.

func startCursor(t *testing.T, home string) *wireSession {
	t.Helper()
	if home == "" {
		home = t.TempDir()
	}
	t.Setenv("HOME", home)
	t.Setenv(fakeEnv, "1")
	t.Setenv("FAKE_CURSOR", "1")
	s := startDriverWith(t, cursor, home)
	s.expect("hello")
	return s
}

// bareStart is a start with no instructions and no tools.
func bareStart(session string) map[string]any {
	command := map[string]any{"t": "start", "gen": 1, "config": map[string]any{}, "tools": []any{}}
	if session != "" {
		command["session"] = session
	}
	return command
}

// Cursor offers no documented way to be given instructions, nor one to keep
// CYFR's tools apart from the person's servers: a start with either ends
// unsupported, with no session made and nothing asked of the person's
// servers.
func TestCursorIsGivenNoInstructionsAndNoTools(t *testing.T) {
	withSystem, withTools := bareStart(""), bareStart("")
	withSystem["system"], withTools["tools"] = "be brief", []any{filesTool}
	for name, start := range map[string]map[string]any{"instructions": withSystem, "tools": withTools} {
		s := startCursor(t, "")
		s.send(start)
		if s.exit() != 1 || s.why() != "unsupported" || len(fakeSessions(s.home)) != 0 {
			t.Fatalf("%s: the start ends unsupported, before any session: %s", name, s.output())
		}
	}
}

// A session of Cursor's runs, takes no message mid-turn, reports no usage,
// goes on by its load, and is gone only once its whole listing lacks it: its
// own answer to the load is any invalid parameter's.
func TestCursorsSessionRunsAndGoesOnByItsLoad(t *testing.T) {
	s := startCursor(t, "")
	s.send(bareStart(""))
	session := s.expect("started")["session"].(string)
	postText(s, "stp_1", "trn_1", "slow")
	s.expect("text")
	s.send(map[string]any{"t": "post", "id": "stp_2", "work": "trn_1", "content": []any{map[string]any{"type": "text", "text": "the steer"}}})
	if e := s.expect("later"); e["id"] != "stp_2" {
		t.Fatalf("a post mid-turn is later: %v", e)
	}
	if usage := ofType(s.until("idle"), "usage"); usage[0]["accounting"] != "unavailable" || usage[0]["models"] != nil {
		t.Fatalf("no counts are unavailable, never zeros: %v", usage)
	}
	s.end()

	r := startCursor(t, s.home)
	r.send(bareStart(session))
	if e := r.expect("started"); e["session"] != session || e["fresh"] != false {
		t.Fatalf("a load goes on with the session: %v", e)
	}
	r.end()
	fakeKeep(s.home, nil)
	g := startCursor(t, s.home)
	g.send(bareStart(session))
	if e := g.next(); e["t"] != "gone" {
		t.Fatalf("a session no page lists is gone: %v", e)
	}
}

// Cursor lists its models in a session alone and has no documented way to
// remove one: with none running its listing is unsupported, and no session
// is made; a running session's are listed. Its removal is unsupported too.
func TestCursorListsARunningSessionsModelsAndRemovesNone(t *testing.T) {
	s := startCursor(t, "")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	if e := s.expect("refused"); e["why"] != "unsupported" || len(fakeSessions(s.home)) != 0 {
		t.Fatalf("a listing makes no session it could not remove: %v", e)
	}
	s.send(bareStart(""))
	session := s.expect("started")["session"].(string)
	s.send(map[string]any{"t": "models", "id": "mdl_2"})
	if e := s.expect("models"); !reflect.DeepEqual(e["models"], []any{map[string]any{"id": "auto", "name": "Auto", "efforts": []any{}},
		map[string]any{"id": "composer", "name": "Composer", "efforts": []any{}}}) {
		t.Fatalf("a running session's models are listed: %v", e)
	}
	s.end()
	f := startCursor(t, s.home)
	f.send(map[string]any{"t": "forget", "id": "obx_1", "session": session})
	if e := f.expect("refused"); e["why"] != "unsupported" || !strings.Contains(e["reason"].(string), "keeps its own copy") || len(fakeSessions(s.home)) != 1 {
		t.Fatalf("a removal is unsupported and removes nothing: %v", e)
	}
}
