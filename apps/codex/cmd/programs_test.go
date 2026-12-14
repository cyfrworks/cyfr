// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/prompt"
)

// Programs and connections are two families: each list sends one request to
// its own tool, and prints that tool's rows.
func TestProgramsAndConnectionsListTheirOwnTool(t *testing.T) {
	for _, c := range []struct{ family, answer, row string }{
		{"programs", `{"programs":[{"name":"gh","status":"running","enabled":true,"tool_count":3,"talk":"mcp"}],"count":1}`, "gh"},
		{"connections", `{"connections":[{"name":"notion","status":"connected","enabled":false,"tool_count":5}],"count":1}`, "notion"},
	} {
		srv := newCLIServer(t, "", c.answer)
		out, err := runCLI(t, srv, c.family, "list")
		if err != nil {
			t.Fatalf("cyfr %s list: %v", c.family, err)
		}
		if srv.count() != 1 {
			t.Fatalf("cyfr %s list sent %d requests", c.family, srv.count())
		}
		if name, args := srv.call(0); name != c.family || !reflect.DeepEqual(args, map[string]any{"action": "list"}) {
			t.Fatalf("cyfr %s list asked %s %v", c.family, name, args)
		}
		if !strings.Contains(out, c.row) {
			t.Fatalf("cyfr %s list does not print %s:\n%s", c.family, c.row, out)
		}
	}
}

// A refresh with no name is the batch, sent named: all: true, never an
// omitted name; with a name it names that one alone, a blank one included,
// which the tool refuses.
func TestProgramsAndConnectionsRefreshNameTheirScope(t *testing.T) {
	for _, family := range []string{"programs", "connections"} {
		for _, c := range []struct {
			args []string
			want map[string]any
		}{
			{nil, map[string]any{"action": "refresh", "all": true}},
			{[]string{"gh"}, map[string]any{"action": "refresh", "name": "gh"}},
			{[]string{""}, map[string]any{"action": "refresh", "name": ""}},
		} {
			srv := newCLIServer(t, "", `{"refreshed":[],"failed":[]}`)
			if _, err := runCLI(t, srv, append([]string{family, "refresh"}, c.args...)...); err != nil {
				t.Fatalf("cyfr %s refresh %q: %v", family, c.args, err)
			}
			if srv.count() != 1 {
				t.Fatalf("cyfr %s refresh %q sent %d requests", family, c.args, srv.count())
			}
			if name, args := srv.call(0); name != family || !reflect.DeepEqual(args, c.want) {
				t.Fatalf("cyfr %s refresh %q asked %s %v, want %v", family, c.args, name, args, c.want)
			}
		}
	}
}

// A probe the owner answers as failed fails the command: cyfr programs test
// and cyfr connections test print the owner's own words and exit non-zero,
// never a success with an error inside.
func TestProgramsAndConnectionsTestAFailedProbeExitsNonZero(t *testing.T) {
	for _, c := range []struct{ family, name string }{{"programs", "gh"}, {"connections", "notion"}} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, `{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"the server hung up"}]}}`)
		}))
		t.Cleanup(srv.Close)
		t.Setenv("HOME", t.TempDir())
		t.Setenv("CYFR_TOKEN", "cyfr-test-session")

		_, err := runCLIAt(t, srv.URL, c.family, "test", c.name)
		if err == nil || !strings.Contains(err.Error(), "the server hung up") {
			t.Fatalf("cyfr %s test of a failed probe: err = %v, want the owner's words", c.family, err)
		}
	}
}

// A restart moved the epoch whatever followed: one whose program is not
// ready says so, with the owner's reason, and exits non-zero; a ready one
// succeeds.
func TestProgramsRestartThatIsNotReadyExitsNonZero(t *testing.T) {
	srv := newCLIServer(t, "", `{"status":"error","error":"no tools answered","epoch":4,"action":"restarted"}`)
	_, err := runCLI(t, srv, "programs", "restart", "gh")
	if err == nil || !strings.Contains(err.Error(), "epoch 4") || !strings.Contains(err.Error(), "not ready: no tools answered") {
		t.Fatalf("a restart that is not ready: err = %v", err)
	}
	if srv.count() != 1 {
		t.Fatalf("a restart sent %d requests, want 1: nothing is retried", srv.count())
	}

	ready := newCLIServer(t, "", `{"status":"ready","epoch":5,"action":"restarted"}`)
	if _, err := runCLI(t, ready, "programs", "restart", "gh"); err != nil {
		t.Fatalf("a ready restart: %v", err)
	}
}

// cyfr connections delete is asked as every destroying act is: at a
// terminal the owner's sentence and the name typed, a positional name
// included, and nothing else asks; with no terminal it runs unasked and
// prints what the owner says it removed. It is bound to what it read: the
// connection is read by its name and the delete carries the id read, so
// a connection made under the name since is left (the owner refuses it).
func TestConnectionsDeleteAsksForTheNameTypedAndSendsTheIdItRead(t *testing.T) {
	mark, ok := ops.Destroys["connections.delete"]
	if !ok || mark.Person {
		t.Fatalf("connections.delete is not marked as a key's destroying act: %+v", mark)
	}
	read := `{"id":"cnx_1","name":"notion","url":"https://mcp.notion.example","epoch":3}`
	answer := `{"deleted":"notion","id":"cnx_1"}`

	term := onDestroyTerminal(t, true)
	srv := newCLIServer(t, "", read, answer)
	term.lines <- []byte("notio")
	out, err := runCLI(t, srv, "connections", "delete", "notion")
	if err == nil || !strings.Contains(err.Error(), "Nothing was destroyed") || srv.count() != 1 {
		t.Fatalf("a wrong name: err = %v, %d calls, want the read alone", err, srv.count())
	}
	if !strings.Contains(out, mark.Sentence) {
		t.Fatalf("the ask shows no sentence: %q", out)
	}

	srv = newCLIServer(t, "", read, answer)
	term.lines <- []byte("notion")
	out, err = runCLI(t, srv, "connections", "delete", "notion")
	if err != nil {
		t.Fatalf("the right name: %v", err)
	}
	if !strings.Contains(out, "cnx_1") {
		t.Errorf("at a terminal the remove said nothing of what went: %q", out)
	}
	if name, args := srv.call(0); srv.count() != 2 || name != "connections" ||
		!reflect.DeepEqual(args, map[string]any{"action": "get", "name": "notion"}) {
		t.Fatalf("the read: %d calls, %s %v", srv.count(), name, args)
	}
	if name, args := srv.call(1); name != "connections" ||
		!reflect.DeepEqual(args, map[string]any{"action": "delete", "name": "notion", "id": "cnx_1"}) {
		t.Fatalf("the delete: %s %v, not the id read", name, args)
	}

	onDestroyTerminal(t, false)
	unasked := newCLIServer(t, "", read, answer)
	out, err = runCLI(t, unasked, "connections", "delete", "notion")
	if err != nil || unasked.count() != 2 {
		t.Fatalf("with no terminal: err = %v, %d calls", err, unasked.count())
	}
	if _, args := unasked.call(1); args["id"] != "cnx_1" {
		t.Fatalf("with no terminal the delete sent %v, not the id read", args)
	}
	want := "connections.delete name notion: " + mark.Sentence + "\n  Removed: notion\n"
	if !strings.Contains(out, want) {
		t.Fatalf("with no terminal printed %q, want %q", out, want)
	}
	if strings.Count(out, mark.Sentence) != 1 || strings.Contains(out, "Connection 'notion' removed.") {
		t.Errorf("with no terminal it said what went more than once: %q", out)
	}
}

// The remove's picker offers each connection by the id listed, with its
// name and status to read: the row the person picks is the row removed,
// never whatever holds its name by then.
func TestConnectionsRemove_ThePickerOffersTheListedId(t *testing.T) {
	srv := newCLIServer(t, "", `{"connections":[{"name":"notion","id":"cnx_1","status":"ready"},{"name":"linear","id":"cnx_2","status":"disconnected"}],"count":2}`)
	names := map[string]string{}
	opts, err := connectionIDs(t.Context(), clientAt(srv.URL), names)
	if err != nil {
		t.Fatal(err)
	}
	want := []prompt.Option{{Label: "notion (ready)", Value: "cnx_1"}, {Label: "linear (disconnected)", Value: "cnx_2"}}
	if !reflect.DeepEqual(opts, want) || names["cnx_1"] != "notion" || names["cnx_2"] != "linear" {
		t.Errorf("offered %v naming %v, want %v", opts, names, want)
	}
}

// An enable or a disable prints what the owner says it changed: nothing,
// for what was already so, a connection's as a program's; the sessions a
// disable ended, and each it could not confirm ended, by name.
func TestProgramsAndConnectionsToggleReceipts(t *testing.T) {
	for _, sample := range []struct{ family, action, answer, message string }{
		{"programs", "enable", `{"name":"shell","changed":false,"enabled":true,"epoch":1}`, "nothing changed"},
		{"programs", "disable", `{"name":"shell","changed":true,"enabled":false,"epoch":2,"ended":[{"session":"terminal-sample","by":"person"}],"unconfirmed":[]}`, "terminal-sample (person)"},
		{"programs", "disable", `{"name":"shell","changed":true,"enabled":false,"epoch":2,"ended":[],"unconfirmed":[{"session":"terminal-paused"}]}`, "not confirmed ended"},
		{"connections", "enable", `{"name":"relay","changed":false,"enabled":true,"epoch":1}`, "nothing changed"},
		{"connections", "disable", `{"name":"relay","changed":false,"enabled":false,"epoch":1}`, "nothing changed"},
	} {
		srv := newCLIServer(t, "", sample.answer)
		out, err := runCLI(t, srv, sample.family, sample.action, "shell")
		if err != nil || srv.count() != 1 || !strings.Contains(out, sample.message) {
			t.Errorf("%s %s printed %q, %v, %d calls", sample.family, sample.action, out, err, srv.count())
		}
	}
}
