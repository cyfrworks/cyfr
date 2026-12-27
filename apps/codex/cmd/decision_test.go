// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
	"github.com/spf13/pflag"
)

// listFlags is a fresh set of `cyfr decision list`'s flags, set as given.
func listFlags(t *testing.T, set map[string]string) *pflag.FlagSet {
	t.Helper()
	flags := pflag.NewFlagSet("list", pflag.ContinueOnError)
	addDecisionListFlags(flags)
	for name, value := range set {
		if err := flags.Set(name, value); err != nil {
			t.Fatalf("set --%s: %v", name, err)
		}
	}
	return flags
}

func encode(t *testing.T, args any) string {
	t.Helper()
	encoded, err := json.Marshal(args)
	if err != nil {
		t.Fatal(err)
	}
	return string(encoded)
}

func TestDecisionListArgs_MapsEachFilterFlag(t *testing.T) {
	args, err := decisionListArgs(listFlags(t, map[string]string{
		"tool":          "storage",
		"admission":     "refused",
		"refusal-class": "forbidden",
		"since":         "2026-09-01T00:00:00Z",
		"request":       "req_01abc",
		"limit":         "5",
	}))
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	want := `{"action":"list","request_id":"req_01abc","tool":"storage","admission":"refused",` +
		`"refusal_class":"forbidden","since":"2026-09-01T00:00:00Z","limit":5}`
	if got := encode(t, args); got != want {
		t.Errorf("want %s, got %s", want, got)
	}
}

func TestDecisionListArgs_SendsOnlyTheActionByDefault(t *testing.T) {
	args, err := decisionListArgs(listFlags(t, nil))
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if got := encode(t, args); got != `{"action":"list"}` {
		t.Errorf("want only the action, got %s", got)
	}
}

func TestDecisionListFlags_NameNoAthanor(t *testing.T) {
	flags := pflag.NewFlagSet("list", pflag.ContinueOnError)
	addDecisionListFlags(flags)
	if flags.Lookup("athanor") != nil {
		t.Errorf("the list reads the caller's athanor and takes none to name")
	}
}

func TestDecisionRows_BlankForAbsentFields(t *testing.T) {
	var listed ops.DecisionListAnswer
	answer := contractAnswer(t, "decision.list", "decisions", "full", map[string]any{"decisions": []any{
		map[string]any{
			"call_id": "call_1", "parent_call_id": nil, "request_id": nil, "user_id": nil, "athanor_id": nil,
			"plane": "external", "tool": "storage", "action": "get", "admission": "admitted",
			"refusal_class": nil, "reason": nil, "completion": "succeeded", "completion_class": nil,
			"inserted_at": "2026-09-25T00:00:00Z", "completed_at": nil, "duration_ms": nil,
		},
	}})
	var result map[string]any
	if err := json.Unmarshal([]byte(answer), &result); err != nil {
		t.Fatal(err)
	}
	if err := ops.ReadAnswer(result, &listed); err != nil {
		t.Fatal(err)
	}
	rows := decisionRows(listed)
	if len(rows) != 1 {
		t.Fatalf("want one row, got %d", len(rows))
	}
	if rows[0]["refusal_class"] != "" || rows[0]["completion"] != "succeeded" || rows[0]["call_id"] != "call_1" {
		t.Errorf("unexpected row %v", rows[0])
	}
}

// cyfr decision list reads the least answer decision.list may give, and
// an answer it cannot read is the command's error, never a table of blanks.
func TestDecisionList_ReadsItsAnswerTyped(t *testing.T) {
	srv := newCLIServer(t, "", contractAnswer(t, "decision.list", "decisions", "least", nil))
	if out, err := runCLI(t, srv, "decision", "list"); err != nil {
		t.Fatalf("decision list read its least answer as %v:\n%s", err, out)
	}

	srv = newCLIServer(t, "", `{"decisions":[{"call_id":"call_1","tool":"storage"}]}`)
	out, err := runCLI(t, srv, "decision", "list")
	if err == nil || strings.Contains(out, "call_1") {
		t.Fatalf("decision list printed a decision it could not read: err = %v\n%s", err, out)
	}
	if !strings.Contains(err.Error(), "CYFR's answer to decision.list is not the shape this command line reads.") {
		t.Errorf("unexpected error %v", err)
	}
}

// TestDecisionCommandTree pins the surface and the help's words: the id a
// decision is read by is its call id, and the host's own decisions, which a
// key never reads, are not offered here.
func TestDecisionCommandTree(t *testing.T) {
	for _, name := range []string{"list", "get", "correlate"} {
		findCommand(t, "decision "+name)
	}
	if findCommand(t, "decision list").Flags().Lookup("global") != nil ||
		findCommand(t, "decision get").Flags().Lookup("global") != nil {
		t.Error("decision list and get take no --global")
	}
	if get := findCommand(t, "decision get"); get.Use != "get <call_id>" || !strings.Contains(get.Long, "call_") {
		t.Errorf("decision get reads a call id, got %q / %q", get.Use, get.Long)
	}
	if log := findCommand(t, "log get"); log.Use != "get <call_id>" || !strings.Contains(log.Long, "call_") {
		t.Errorf("log get reads the row's call id, got %q / %q", log.Use, log.Long)
	}
	if !strings.Contains(findCommand(t, "log correlate").Long, "decisions") {
		t.Error("log correlate's help names the decisions it answers")
	}
}

// cyfr log list shows each row's request id beside its call id: the call id
// is what log get reads, the request id what correlate reads.
func TestLogList_ShowsTheRequestIdBesideTheCallId(t *testing.T) {
	row := map[string]any{
		"id": "call_1", "request_id": "req_1", "user_id": "usr_1", "tool": "storage", "action": "get",
		"via": "api", "status": "success", "duration_ms": 3, "timestamp": "2026-12-01T00:00:00Z",
		"routed_to": nil, "refusal_class": nil, "input": nil, "output": nil, "error": nil,
	}
	srv := newCLIServer(t, "", contractAnswer(t, "call_log.list", "logs", "least", map[string]any{"logs": []any{row}}))
	out, err := runCLI(t, srv, "log", "list")
	if err != nil {
		t.Fatalf("log list answered %v:\n%s", err, out)
	}
	lines := strings.Split(strings.TrimSpace(out), "\n")
	if len(lines) != 3 {
		t.Fatalf("want a header, its rule and one row, got:\n%s", out)
	}
	header, fields := strings.Fields(lines[0]), strings.Fields(lines[2])
	if len(header) < 2 || header[0] != "id" || header[1] != "request_id" || len(fields) < 2 || fields[0] != "call_1" || fields[1] != "req_1" {
		t.Errorf("want the request id beside the call id, got:\n%s", out)
	}
}

// cyfr log list says where the log begins on stderr, whatever rows it
// shows, and stdout carries the rows alone: what a pipe reads is a table.
func TestLogList_SaysWhereTheLogBeginsBesideTheRows(t *testing.T) {
	list := func(answer string) (string, string) {
		srv := newCLIServer(t, "", answer)
		t.Setenv("HOME", t.TempDir())
		t.Setenv("CYFR_TOKEN", "cyfr-test-session")
		return outputs(t, func() {
			if err := executeAt(t, srv.URL, "log", "list"); err != nil {
				t.Errorf("log list of %s: %v", answer, err)
			}
		})
	}
	out, errOut := list(`{"logs":[],"begins_at":"2026-12-19T15:06:00Z"}`)
	if want := "The call log begins at 2026-12-19T15:06:00Z: it holds no earlier call.\n"; errOut != want {
		t.Errorf("stderr reads %q, want %q", errOut, want)
	}
	if strings.Contains(out, "begins") || !strings.HasPrefix(out, "id ") {
		t.Errorf("stdout carries more than the rows:\n%s", out)
	}
	if _, errOut := list(`{"logs":[],"begins_at":null}`); errOut != "" {
		t.Errorf("an empty log said %q", errOut)
	}
}

// An answer cyfr log list cannot read, one without its logs among them, is
// the command's error, never an empty table that says no call was made.
func TestLogList_AnAnswerItCannotReadIsAnError(t *testing.T) {
	for _, answer := range []string{`{}`, `{"logs":[{"id":"call_1","tool":"storage"}]}`} {
		srv := newCLIServer(t, "", answer)
		out, err := runCLI(t, srv, "log", "list")
		if err == nil {
			t.Fatalf("log list read %s as a table:\n%s", answer, out)
		}
		if !strings.Contains(err.Error(), "CYFR's answer to call_log.list is not the shape this command line reads.") {
			t.Errorf("%s: unexpected error %v", answer, err)
		}
	}
}

// A read cyfr decision list, log list and status show is held to its
// declaration in both output modes: --json changes how a readable answer is
// printed, never whether it is read. An answer it cannot read is the
// command's error under either.
func TestRecordsReads_TypedInBothOutputModes(t *testing.T) {
	for _, c := range []struct {
		args, answer string
		ok           bool
	}{
		{"decision list", `{"decisions":[]}`, true},
		{"log list", `{"logs":[],"begins_at":null}`, true},
		{"decision list", `{"decisions":["not a decision"]}`, false},
		{"log list", `{}`, false},
		{"status", `{"status":"ok","services":{"registry":"ok"}}`, false},
		{"status", contractAnswer(t, "system.status", "all", "least", nil), true},
		{"status --scope arca", contractAnswer(t, "system.status", "service", "least", nil), true},
	} {
		for _, mode := range []string{"", " --json"} {
			t.Run(c.args+mode, func(t *testing.T) {
				srv := newCLIServer(t, "", c.answer)
				out, err := runCLI(t, srv, strings.Fields(c.args+mode)...)
				if (err == nil) != c.ok {
					t.Fatalf("%s: want success %v, got err = %v\n%s", c.answer, c.ok, err, out)
				}
				if c.ok && mode != "" && !json.Valid([]byte(out)) {
					t.Errorf("--json printed no JSON: %s", out)
				}
			})
		}
	}
}

// A call row whose via, status or refusal class is outside its vocabulary is
// not one cyfr log list reads.
func TestLogList_RefusesAValueOutsideItsVocabulary(t *testing.T) {
	for _, key := range []string{"via", "status", "refusal_class"} {
		t.Run(key, func(t *testing.T) {
			row := map[string]any{
				"id": "call_1", "request_id": "req_1", "user_id": "usr_1", "tool": "storage", "action": "get",
				"via": "api", "status": "success", "duration_ms": 3, "timestamp": "2026-12-01T00:00:00Z",
				"routed_to": nil, "refusal_class": nil, "input": nil, "output": nil, "error": nil,
			}
			row[key] = "__unknown__"
			srv := newCLIServer(t, "", contractAnswer(t, "call_log.list", "logs", "least", map[string]any{"logs": []any{row}}))
			out, err := runCLI(t, srv, "log", "list")
			if err == nil || strings.Contains(out, "call_1") {
				t.Errorf("log list read an unknown %s: err = %v\n%s", key, err, out)
			}
		})
	}
}
