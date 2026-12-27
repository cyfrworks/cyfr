// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux && !cyfr_v2

package cmd

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
)

// At a terminal as in a script, a reference with no version is the
// owner's to resolve: cyfr pull sends it as typed, never pinned to a
// version a search found, and cyfr fork sends it as typed and says CYFR's
// refusal. Nothing is looked up first.
func TestPullAndFork_AtATerminalSendTheBareReference(t *testing.T) {
	for _, c := range []struct {
		command, answer, refused string
		more                     []string
	}{
		{command: "run", more: []string{"api#read"}, answer: `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text",` +
			`"text":"{\"status\":\"completed\",\"reference\":\"r:acme.weather:2.0.0\"}"}]}}`},
		{command: "pull", answer: `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text",` +
			`"text":"{\"status\":\"pulled\",\"entry_ref\":\"r:acme.weather:1.2.0\"}"}]}}`},
		{command: "fork", answer: `{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text",` +
			`"text":"Version is required for fork. Example: r:acme.my-tool:1.0.0"}]}}`,
			refused: "Version is required for fork. Example: r:acme.my-tool:1.0.0"},
	} {
		t.Run(c.command, func(t *testing.T) {
			t.Setenv("HOME", t.TempDir())
			t.Setenv("CYFR_TOKEN", "cyfr-test-session")
			forgetFlags(t, c.command)
			srv := newLookupServer(t, c.answer)
			onATerminal(t)

			args := append([]string{c.command, "r:acme.weather"}, c.more...)
			err := runAtTerminal(context.Background(), append(args, "--url", srv.URL)...)

			if c.refused == "" && err != nil {
				t.Fatalf("cyfr %s at a terminal: %v", c.command, err)
			}
			if c.refused != "" && (err == nil || !strings.Contains(err.Error(), c.refused)) {
				t.Fatalf("cyfr %s of a bare reference answered %v, want CYFR's refusal %q", c.command, err, c.refused)
			}
			requests := srv.requests()
			if len(requests) != 1 {
				t.Fatalf("the server was asked %d times, want only the %s: %v", len(requests), c.command, requests)
			}
			var req struct {
				Params struct {
					Arguments map[string]any `json:"arguments"`
				} `json:"params"`
			}
			if err := json.Unmarshal([]byte(requests[0]), &req); err != nil {
				t.Fatalf("unreadable request: %v", err)
			}
			if req.Params.Arguments["action"] != c.command || req.Params.Arguments["reference"] != "r:acme.weather" {
				t.Errorf("cyfr %s sent %v, want the bare reference", c.command, req.Params.Arguments)
			}
		})
	}
}

// At a terminal, inspect of a reference with no version takes the newest
// version this athanor holds of that publisher's entry: it asks the local
// list, never the search, which may reach the registry and name a version
// not held.
func TestInspect_AtATerminalTakesTheNewestVersionHeld(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv("CYFR_TOKEN", "cyfr-test-session")
	forgetFlags(t, "inspect")
	// One answer serves both calls: the picker's list reads its entries,
	// and the inspect its declared answer, which ignores a field it does
	// not name.
	text := contractAnswer(t, "entry.inspect", "entry", "least", map[string]any{"total": 3,
		"offered": []any{},
		"entries": declaredRows(t, "entry.list", "rows", "entries",
			map[string]any{"entry_ref": "r:acme.weather:1.0.0"},
			map[string]any{"entry_ref": "r:acme.weather:2.0.0"},
			map[string]any{"entry_ref": "r:another.weather:3.0.0"},
		)})
	envelope, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 1, "result": map[string]any{
		"content": []any{map[string]any{"type": "text", "text": text}},
	}})
	if err != nil {
		t.Fatal(err)
	}
	srv := newLookupServer(t, string(envelope))
	onATerminal(t)

	if err := runAtTerminal(context.Background(), "inspect", "r:acme.weather", "--url", srv.URL); err != nil {
		t.Fatalf("cyfr inspect at a terminal: %v", err)
	}
	requests := srv.requests()
	if len(requests) != 2 {
		t.Fatalf("the server was asked %d times, want the list and the inspect: %v", len(requests), requests)
	}
	sent := make([]map[string]any, len(requests))
	for i, body := range requests {
		var req struct {
			Params struct {
				Arguments map[string]any `json:"arguments"`
			} `json:"params"`
		}
		if err := json.Unmarshal([]byte(body), &req); err != nil {
			t.Fatalf("unreadable request: %v", err)
		}
		sent[i] = req.Params.Arguments
	}
	if sent[0]["action"] != "list" || sent[0]["kind"] != "r" {
		t.Errorf("the lookup sent %v, want the list of reagents held", sent[0])
	}
	if sent[1]["action"] != "inspect" || sent[1]["reference"] != "r:acme.weather:2.0.0" {
		t.Errorf("inspect sent %v, want the newest version held, r:acme.weather:2.0.0", sent[1])
	}
}
