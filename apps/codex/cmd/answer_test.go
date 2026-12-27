// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
)

// contractAnswer is the example of operation's answer entry, its "full" or
// "least" (Prima.Operation.example_answer/3), from the operation contract's
// vector, with the fields in set put over it, as a server answers it.
func contractAnswer(t *testing.T, operation, entry, size string, set map[string]any) string {
	t.Helper()
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "operation_contract.json"))
	if err != nil {
		t.Fatal(err)
	}
	var vector struct {
		Operations []struct {
			Tool    string                                `json:"tool"`
			Action  string                                `json:"action"`
			Answers map[string]map[string]json.RawMessage `json:"answers"`
		} `json:"operations"`
	}
	if err := json.Unmarshal(raw, &vector); err != nil {
		t.Fatal(err)
	}
	for _, op := range vector.Operations {
		if op.Tool+"."+op.Action != operation {
			continue
		}
		example, ok := op.Answers[entry][size]
		if !ok {
			t.Fatalf("%s declares no %s answer %s", operation, size, entry)
		}
		if len(set) == 0 {
			return string(example)
		}
		// Numbers kept as the vector writes them.
		var answer any
		decoder := json.NewDecoder(bytes.NewReader(example))
		decoder.UseNumber()
		if err := decoder.Decode(&answer); err != nil {
			t.Fatal(err)
		}
		if record, ok := answer.(map[string]any); ok {
			for key, value := range set {
				record[key] = value
			}
		}
		encoded, err := json.Marshal(answer)
		if err != nil {
			t.Fatal(err)
		}
		return string(encoded)
	}
	t.Fatalf("the vector holds no %s", operation)
	return ""
}

// outputs runs fn and answers what it wrote to stdout and to stderr, apart.
func outputs(t *testing.T, fn func()) (string, string) {
	t.Helper()
	stdout, stderr := os.Stdout, os.Stderr
	rOut, wOut, _ := os.Pipe()
	rErr, wErr, _ := os.Pipe()
	os.Stdout, os.Stderr = wOut, wErr
	defer func() { os.Stdout, os.Stderr = stdout, stderr }()
	fn()
	wOut.Close()
	wErr.Close()
	var out, errOut bytes.Buffer
	_, _ = io.Copy(&out, rOut)
	_, _ = io.Copy(&errOut, rErr)
	return out.String(), errOut.String()
}

// A completed act's answer the command line cannot read is shown once as
// given, under either output, with one line on stderr; the act is not
// called refused.
func TestAnswered_AnActsUnreadableAnswerIsShownAsGiven(t *testing.T) {
	t.Cleanup(func() { flagJSON = false })
	unreadable := map[string]any{"deleted": true, "name": "nightly"}

	for _, json_ := range []bool{false, true} {
		flagJSON = json_
		var answer ops.ScheduleDeleteAnswer
		var read bool
		out, errOut := outputs(t, func() { read = answered("schedule.delete", unreadable, &answer) })
		if read {
			t.Fatalf("--json=%v: an answer without schedule_id was read", json_)
		}
		if errOut != "cyfr: CYFR's answer to schedule.delete is not the shape this command line reads; shown as given.\n" {
			t.Errorf("--json=%v: stderr %q", json_, errOut)
		}
		if strings.Count(out, "nightly") != 1 {
			t.Errorf("--json=%v: the answer was not shown once: %q", json_, out)
		}
		if json_ {
			var shown map[string]any
			if err := json.Unmarshal([]byte(out), &shown); err != nil || shown["name"] != "nightly" {
				t.Errorf("--json: printed %q, not the answer as JSON", out)
			}
		}
	}

	flagJSON = false
	var answer ops.ScheduleDeleteAnswer
	out, errOut := outputs(t, func() {
		if !answered("schedule.delete", map[string]any{"deleted": true, "name": "nightly", "schedule_id": "sched_1"}, &answer) {
			t.Error("a readable answer was not read")
		}
	})
	if out != "" || errOut != "" || answer.ScheduleId != "sched_1" {
		t.Errorf("a readable answer printed %q %q, read %+v", out, errOut, answer)
	}
}

// What answered says it showed is on the screen, an empty object and null
// included, under either output.
func TestAnswered_ShowsAnEmptyOrNullAnswer(t *testing.T) {
	t.Cleanup(func() { flagJSON = false })
	for _, asJSON := range []bool{false, true} {
		flagJSON = asJSON
		for _, result := range []map[string]any{{}, nil} {
			var answer ops.ScheduleDeleteAnswer
			out, _ := outputs(t, func() { answered("schedule.delete", result, &answer) })
			if strings.TrimSpace(out) == "" {
				t.Errorf("--json=%v: nothing shown for %#v", asJSON, result)
			}
		}
	}
}

// The examples reach a reader as the vector writes them, numbers kept.
func TestContractAnswer_KeepsTheVectorsNumbers(t *testing.T) {
	full := contractAnswer(t, "schedule.get", "schedule", "full", nil)
	for _, number := range []string{"9007199254740993", "1.0"} {
		if !strings.Contains(full, number) {
			t.Errorf("the example lost %s: %s", number, full)
		}
	}
}

// declaredRows are the rows of operation's declared full answer, its
// list under key: one row for each of rows, the full example's row with
// fields set from each of rows in turn.
func declaredRows(t *testing.T, operation, entry, key string, rows ...map[string]any) []any {
	t.Helper()
	var full map[string]any
	if err := json.Unmarshal([]byte(contractAnswer(t, operation, entry, "full", nil)), &full); err != nil {
		t.Fatal(err)
	}
	listed, _ := full[key].([]any)
	if len(listed) == 0 {
		t.Fatalf("%s's full %s answer lists no %s", operation, entry, key)
	}
	declared := make([]any, 0, len(rows))
	for _, fields := range rows {
		row := map[string]any{}
		for name, value := range listed[0].(map[string]any) {
			row[name] = value
		}
		for name, value := range fields {
			row[name] = value
		}
		declared = append(declared, row)
	}
	return declared
}
