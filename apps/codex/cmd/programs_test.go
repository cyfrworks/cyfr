// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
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
		{"programs", contractAnswer(t, "programs.list", "programs", "least", map[string]any{
			"programs": []any{map[string]any{"name": "gh", "id": "prg_1", "epoch": 1, "brain": false, "talk": "mcp",
				"home": "scratch", "enabled": true, "status": "running", "tool_count": 3, "vault_refs": []any{}}},
			"count": 1,
		}), "gh"},
		{"connections", contractAnswer(t, "connections.list", "connections", "least", map[string]any{
			"connections": []any{map[string]any{"name": "notion", "id": "cnx_1", "epoch": 1, "url": "https://mcp.notion.example",
				"enabled": false, "status": "connected", "tool_count": 5, "vault_refs": []any{}}},
			"count": 1,
		}), "notion"},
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
	srv := newCLIServer(t, "", contractAnswer(t, "programs.restart", "failed", "least",
		map[string]any{"status": "error", "error": "no tools answered", "epoch": 4}))
	_, err := runCLI(t, srv, "programs", "restart", "gh")
	if err == nil || !strings.Contains(err.Error(), "epoch 4") || !strings.Contains(err.Error(), "not ready: no tools answered") {
		t.Fatalf("a restart that is not ready: err = %v", err)
	}
	if srv.count() != 1 {
		t.Fatalf("a restart sent %d requests, want 1: nothing is retried", srv.count())
	}

	ready := newCLIServer(t, "", contractAnswer(t, "programs.restart", "ready", "least",
		map[string]any{"status": "ready", "epoch": 5}))
	if _, err := runCLI(t, ready, "programs", "restart", "gh"); err != nil {
		t.Fatalf("a ready restart: %v", err)
	}
}

// cyfr connections delete is asked as every destroying act is: at a
// terminal the page's question and the name typed, a positional name
// included, and nothing else asks; with no terminal it runs unasked and
// prints what the owner says it removed. It is bound to what it read: the
// connection is read by its name and the delete carries the id read, so
// a connection made under the name since is left (the owner refuses it).
func TestConnectionsDeleteAsksForTheNameTypedAndSendsTheIdItRead(t *testing.T) {
	mark, ok := ops.Destroys["connections.delete"]
	if !ok || mark.Person {
		t.Fatalf("connections.delete is not marked as a key's destroying act: %+v", mark)
	}
	read := contractAnswer(t, "connections.get", "connection", "least",
		map[string]any{"id": "cnx_1", "name": "notion", "url": "https://mcp.notion.example", "epoch": 3})
	answer := `{"deleted":"notion","id":"cnx_1"}`

	term := onDestroyTerminal(t, true)
	srv := newCLIServer(t, "", read, answer)
	term.lines <- []byte("notio")
	out, err := runCLI(t, srv, "connections", "delete", "notion")
	if err == nil || !strings.Contains(err.Error(), "Nothing was destroyed") || srv.count() != 1 {
		t.Fatalf("a wrong name: err = %v, %d calls, want the read alone", err, srv.count())
	}
	if mark.Sentence != "" || !strings.HasPrefix(out, "Remove the connection notion?\n  Type the name, notion, to go on: ") {
		t.Fatalf("the ask is not the page's question: %q", out)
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
	want := "connections.delete name notion\n  Removed: notion\n"
	if !strings.Contains(out, want) {
		t.Fatalf("with no terminal printed %q, want %q", out, want)
	}
	if strings.Count(out, "connections.delete") != 1 || strings.Contains(out, "Connection 'notion' removed.") {
		t.Errorf("with no terminal it said what went more than once: %q", out)
	}
}

// The remove's picker offers each connection by the id listed, with its
// name and status to read: the row the person picks is the row removed,
// never whatever holds its name by then.
func TestConnectionsRemove_ThePickerOffersTheListedId(t *testing.T) {
	row := func(name, id, status string) map[string]any {
		return map[string]any{"name": name, "id": id, "epoch": 1, "url": "https://" + name + ".example",
			"enabled": true, "status": status, "tool_count": 0, "vault_refs": []any{}}
	}
	srv := newCLIServer(t, "", contractAnswer(t, "connections.list", "connections", "least", map[string]any{
		"connections": []any{row("notion", "cnx_1", "ready"), row("linear", "cnx_2", "disconnected")},
		"count":       2,
	}))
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
	// A program's toggle that moved it is its own entry, which names the
	// sessions it ended.
	toggled := func(operation string, set map[string]any) string {
		entry := "toggled"
		if strings.HasPrefix(operation, "programs.") {
			entry = "unchanged"
			if set["changed"] == true {
				entry = "changed"
			}
		}
		return contractAnswer(t, operation, entry, "least", set)
	}
	for _, sample := range []struct{ family, action, answer, message string }{
		{"programs", "enable", toggled("programs.enable", map[string]any{"name": "shell", "changed": false, "enabled": true, "epoch": 1, "action": "enabled"}), "nothing changed"},
		{"programs", "disable", toggled("programs.disable", map[string]any{"name": "shell", "changed": true, "enabled": false, "epoch": 2, "action": "disabled",
			"ended": []any{map[string]any{"session": "terminal-sample", "by": "person"}}, "unconfirmed": []any{}}), "terminal-sample (person)"},
		{"programs", "disable", toggled("programs.disable", map[string]any{"name": "shell", "changed": true, "enabled": false, "epoch": 2, "action": "disabled",
			"ended": []any{}, "unconfirmed": []any{map[string]any{"session": "terminal-paused"}}}), "not confirmed ended"},
		{"connections", "enable", toggled("connections.enable", map[string]any{"name": "relay", "changed": false, "enabled": true, "epoch": 1, "action": "enabled"}), "nothing changed"},
		{"connections", "disable", toggled("connections.disable", map[string]any{"name": "relay", "changed": false, "enabled": false, "epoch": 1, "action": "disabled"}), "nothing changed"},
	} {
		srv := newCLIServer(t, "", sample.answer)
		out, err := runCLI(t, srv, sample.family, sample.action, "shell")
		if err != nil || srv.count() != 1 || !strings.Contains(out, sample.message) {
			t.Errorf("%s %s printed %q, %v, %d calls", sample.family, sample.action, out, err, srv.count())
		}
	}
}

// without is the JSON answer with the top-level field key taken out.
func without(t *testing.T, answer, key string) string {
	t.Helper()
	var record map[string]any
	if err := json.Unmarshal([]byte(answer), &record); err != nil {
		t.Fatal(err)
	}
	delete(record, key)
	encoded, err := json.Marshal(record)
	if err != nil {
		t.Fatal(err)
	}
	return string(encoded)
}

// A restart moved the epoch however its answer reads: one this command line
// cannot read, its status missing, is shown once as given, under either
// output, with the one line on stderr, and the command succeeds; a status
// other than the owner's "error" is the restart done.
func TestProgramsRestart_AnUnreadableAnswerIsShownOnceAndSucceeds(t *testing.T) {
	least := contractAnswer(t, "programs.restart", "ready", "least", map[string]any{"epoch": 7, "action": "restarted"})
	for _, args := range [][]string{{"programs", "restart", "gh"}, {"programs", "restart", "gh", "--json"}} {
		srv := newCLIServer(t, "", without(t, least, "status"))
		// The command's output holds what it wrote to stderr too.
		out, err := runCLI(t, srv, args...)
		if err != nil || srv.count() != 1 {
			t.Fatalf("%v: err = %v, %d calls, want success and one call", args, err, srv.count())
		}
		if strings.Count(out, "restarted") != 1 {
			t.Errorf("%v: the answer is not shown once as given:\n%s", args, out)
		}
		if strings.Count(out, "CYFR's answer to programs.restart is not the shape this command line reads; shown as given.") != 1 {
			t.Errorf("%v: no one line saying so:\n%s", args, out)
		}
	}

	// A status this command line does not read is the restart done, its
	// answer shown once as given under either output.
	for _, args := range [][]string{{"programs", "restart", "gh"}, {"programs", "restart", "gh", "--json"}} {
		srv := newCLIServer(t, "", contractAnswer(t, "programs.restart", "ready", "least", map[string]any{"epoch": 7, "action": "owner_marker", "status": "starting"}))
		out, err := runCLI(t, srv, args...)
		if err != nil || srv.count() != 1 {
			t.Fatalf("%v: a restart answered starting: err = %v, %d calls", args, err, srv.count())
		}
		if strings.Count(out, "owner_marker") != 1 || strings.Count(out, "shown as given.") != 1 {
			t.Errorf("%v: the answer is not shown once as given:\n%s", args, out)
		}
	}
}

// What a restart, a test, a removal or a delete acts on is picked from a
// list the command line reads, and a removal is bound to the connection it
// read: an answer to either read it cannot read stops the command,
// non-zero, before anything is sent to act.
func TestProgramsAndConnections_AnUnreadablePickStopsBeforeTheAct(t *testing.T) {
	for _, c := range []struct {
		pick   func(*cliServer) error
		answer string
		read   string
	}{
		{func(srv *cliServer) error { _, err := programOptions(t.Context(), clientAt(srv.URL)); return err },
			`{"programs":[{"name":"gh"}],"count":1}`, "programs.list"},
		{func(srv *cliServer) error { _, err := connectionOptions(t.Context(), clientAt(srv.URL)); return err },
			`{"connections":[{"name":"notion"}],"count":1}`, "connections.list"},
		{func(srv *cliServer) error {
			_, err := connectionIDs(t.Context(), clientAt(srv.URL), map[string]string{})
			return err
		}, `{"connections":[{"name":"notion","id":"cnx_1"}],"count":1}`, "connections.list"},
	} {
		srv := newCLIServer(t, "", c.answer)
		if err := c.pick(srv); err == nil || err.Error() != "CYFR's answer to "+c.read+" is not the shape this command line reads; nothing was changed." {
			t.Errorf("a pick from an unreadable %s: err = %v", c.read, err)
		}
	}

	onDestroyTerminal(t, false)
	// An id to act on, and nothing else the read declares.
	srv := newCLIServer(t, "", `{"id":"cnx_1","name":"notion"}`, `{"deleted":"notion","id":"cnx_1"}`)
	_, err := runCLI(t, srv, "connections", "remove", "notion")
	if err == nil || !strings.Contains(err.Error(), "CYFR's answer to connections.get is not the shape this command line reads; nothing was changed.") {
		t.Fatalf("a remove whose read is unreadable: err = %v", err)
	}
	if srv.count() != 1 {
		t.Fatalf("a remove sent %d requests: the delete followed a read it could not read", srv.count())
	}
}

// A completed enable, disable or refresh is done whatever its answer looks
// like: one the command line cannot read is shown once as given and the
// command succeeds. A list it cannot read is the command's error.
func TestProgramsAndConnections_UnreadableAnswers(t *testing.T) {
	for _, args := range [][]string{
		{"programs", "enable", "gh"}, {"programs", "disable", "gh"}, {"programs", "refresh"},
		{"connections", "enable", "notion"}, {"connections", "disable", "notion"}, {"connections", "refresh", "notion"},
	} {
		srv := newCLIServer(t, "", `{"name":"gh"}`)
		out, err := runCLI(t, srv, args...)
		if err != nil || !strings.Contains(out, "is not the shape this command line reads; shown as given.") || !strings.Contains(out, "gh") {
			t.Errorf("%v: err = %v, printed %q, want success shown as given", args, err, out)
		}
	}
	// A read shown is held to its declaration in either output mode.
	for _, c := range []struct {
		args []string
		read string
	}{
		{[]string{"programs", "list"}, "programs.list"},
		{[]string{"connections", "list"}, "connections.list"},
		{[]string{"run", "--list"}, "execution.list"},
		{[]string{"programs", "get", "gh"}, "programs.get"},
		{[]string{"connections", "get", "notion"}, "connections.get"},
		{[]string{"run", "--logs", "exec_1"}, "execution.logs"},
	} {
		for _, json := range []bool{false, true} {
			args := c.args
			if json {
				args = append(append([]string{}, c.args...), "--json")
			}
			forgetRunFlags(t)
			srv := newCLIServer(t, "", `{"count":1}`)
			if _, err := runCLI(t, srv, args...); err == nil || !strings.Contains(err.Error(), "CYFR's answer to "+c.read) {
				t.Errorf("%v: err = %v, want the unreadable %s", args, err, c.read)
			}
		}
	}
}

// A program whose stored hosts do not read is answered with their stored
// text, which the get's declaration holds: the get shows it, in either
// output, and succeeds.
func TestProgramsGet_StoredHostsThatDoNotReadAreShown(t *testing.T) {
	config := map[string]any{"command": "hello", "home": "scratch", "talk": "terminal", "timeout_ms": 10000, "env": map[string]any{}, "hosts": "not a list"}
	for _, args := range [][]string{{"programs", "get", "broken"}, {"programs", "get", "broken", "--json"}} {
		srv := newCLIServer(t, "", contractAnswer(t, "programs.get", "program", "least", map[string]any{"config": config}))
		out, err := runCLI(t, srv, args...)
		if err != nil || !strings.Contains(out, "not a list") {
			t.Errorf("%v: err = %v, printed %q", args, err, out)
		}
	}
}
