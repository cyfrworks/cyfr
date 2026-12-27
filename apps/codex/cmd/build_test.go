// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// cyfr build validate answers in its exit status as in its output: a
// binary the server finds valid exits 0, one it finds not valid fails with
// the server's reason, after the answer is shown.
func TestBuildValidate_ExitsNonZeroWhenNotValid(t *testing.T) {
	valid := newCLIServer(t, "", `{"valid":true,"digest":"sha256:00","size":8,"exports":[]}`)
	if out, err := runCLI(t, valid, "build", "validate", "AGFzbQEAAAA="); err != nil {
		t.Fatalf("a valid binary answered %v:\n%s", err, out)
	}

	invalid := newCLIServer(t, "", `{"valid":false,"reason":"invalid_wasm"}`)
	out, err := runCLI(t, invalid, "build", "validate", "AAAA")
	if err == nil || ExitStatus(err) != exitFailure || err.Error() != "invalid_wasm" {
		t.Fatalf("a binary that is not valid answered %v, want exit 1 with its reason:\n%s", err, out)
	}
	if !strings.Contains(out, "valid:") {
		t.Errorf("the answer was not shown before the failure:\n%s", out)
	}
}

// The refusal the server gave is the failure's whole line: a core module is
// not called "not valid WASM" before its own sentence says what it is.
func TestBuildValidate_PrintsTheRefusalAsGiven(t *testing.T) {
	refusal := "The binary is a core WebAssembly module, not a component; CYFR registers and runs WebAssembly components only."
	srv := newCLIServer(t, "", `{"valid":false,"reason":"core_module","message":"`+refusal+`"}`)
	_, err := runCLI(t, srv, "build", "validate", "AGFzbQEAAAA=")
	if err == nil || err.Error() != refusal {
		t.Fatalf("a core module answered %v, want %q", err, refusal)
	}
}

// A build that fails prints its log once, as many times a line as the build
// said it, and ends on the failure, however much of the progress arrived:
// the refusal carries the whole log again, and its last line may be a
// harmless warning. A refusal that carries no log, and any under --json, is
// said as it came.
func TestBuildCompile_AFailedBuildsLogIsPrintedOnceAndTheFailureLast(t *testing.T) {
	const failure = "Compilation failed (exit 101)"
	const start = "preparing: Preparing source files..."
	const reason = "output: error[E0433]: no `exports`"
	const margin = "output:   |"
	const warning = "output: warning: generated 1 warning"
	whole := failure + ": " + strings.Join([]string{start, reason, margin, margin, warning}, "\n")
	const full = "Build capacity is full (3 concurrent) — retry shortly"

	for _, c := range []struct {
		name, refusal, last string
		progress, after     []string
	}{
		{"all of the progress", whole, failure, []string{start, reason, margin, margin, warning, "error: Build failed"}, nil},
		{"a line lost on the way", whole, failure, []string{start, margin, margin, warning}, []string{reason}},
		{"cut after a repeated line's first", whole, failure, []string{start, reason, margin}, []string{margin, warning}},
		{"the first line lost", whole, failure, []string{reason, margin, margin, warning}, []string{start}},
		{"no progress", whole, failure, nil, []string{start, reason, margin, margin, warning}},
		{"a refusal with no log", full, full, []string{"error: Build failed"}, nil},
	} {
		t.Run(c.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				for _, line := range c.progress {
					phase, message, _ := strings.Cut(line, ": ")
					packet, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "method": "notifications/progress",
						"params": map[string]any{"phase": phase, "message": message}})
					io.WriteString(w, "data: "+string(packet)+"\n\n")
				}
				io.WriteString(w, "data: "+toolError("unavailable", c.refusal)+"\n\n")
			}))
			t.Cleanup(srv.Close)
			t.Setenv("HOME", t.TempDir())
			t.Setenv("CYFR_TOKEN", "cyfr_sk_test")

			want := "Compiling r:local.bad:0.1.0...\n"
			for _, line := range c.progress {
				phase, message, _ := strings.Cut(line, ": ")
				want += "[" + phase + "] " + message + "\n"
			}
			shown := want
			for _, line := range c.after {
				want += line + "\n"
			}
			want += "Error: Compile failed: " + c.last + "\n"

			_, stderr, status := run(t, srv.URL, "build", "compile", "r:local.bad:0.1.0")
			if stderr != want || status != exitFailure {
				t.Errorf("a failed build exits %d and says\n%s\nwant exit %d and\n%s", status, stderr, exitFailure, want)
			}

			encoded, _ := json.Marshal(map[string]string{"class": "unavailable", "message": c.refusal})
			want = shown + string(encoded) + "\n"
			_, stderr, status = run(t, srv.URL, "build", "compile", "r:local.bad:0.1.0", "--json")
			if stderr != want || status != exitFailure {
				t.Errorf("--json exits %d and says\n%s\nwant exit %d and\n%s", status, stderr, exitFailure, want)
			}
		})
	}
}
