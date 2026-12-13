// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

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
	}{
		{"pull", `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text",` +
			`"text":"{\"status\":\"pulled\",\"entry_ref\":\"r:acme.weather:1.2.0\"}"}]}}`, ""},
		{"fork", `{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text",` +
			`"text":"Version is required for fork. Example: r:acme.my-tool:1.0.0"}]}}`,
			"Version is required for fork. Example: r:acme.my-tool:1.0.0"},
	} {
		t.Run(c.command, func(t *testing.T) {
			t.Setenv("HOME", t.TempDir())
			t.Setenv("CYFR_TOKEN", "cyfr-test-session")
			forgetFlags(t, c.command)
			srv := newLookupServer(t, c.answer)
			onATerminal(t)

			err := runAtTerminal(context.Background(), c.command, "r:acme.weather", "--url", srv.URL)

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
