// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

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

// A build that fails prints its log once, as it ran, and ends on the
// failure: the refusal carries the log again, and its last line may be a
// harmless warning. A line the progress did not bring is still shown, and
// --json keeps the refusal whole.
func TestBuildCompile_AFailedBuildsLogIsPrintedOnceAndTheFailureLast(t *testing.T) {
	progress := func(phase, message string) string {
		line, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "method": "notifications/progress",
			"params": map[string]any{"phase": phase, "message": message}})
		return "data: " + string(line) + "\n\n"
	}
	sentence := "Compilation failed (exit 101)"
	whole := sentence + ": preparing: Preparing source files...\noutput: error[E0433]: no `exports`\noutput: lost on the way\noutput: warning: generated 1 warning"
	result, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 1, "result": map[string]any{
		"isError": true, "content": []any{map[string]any{"type": "text", "text": whole}}}})

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, progress("preparing", "Preparing source files...")+
			progress("output", "error[E0433]: no `exports`")+
			progress("output", "warning: generated 1 warning")+
			progress("error", "Build failed")+
			"data: "+string(result)+"\n\n")
	}))
	t.Cleanup(srv.Close)
	t.Setenv("HOME", t.TempDir())
	t.Setenv("CYFR_TOKEN", "cyfr_sk_test")

	_, stderr, status := run(t, srv.URL, "build", "compile", "r:local.bad:0.1.0")
	want := "Compiling r:local.bad:0.1.0...\n" +
		"[preparing] Preparing source files...\n" +
		"[output] error[E0433]: no `exports`\n" +
		"[output] warning: generated 1 warning\n" +
		"[error] Build failed\n" +
		"output: lost on the way\n" +
		"Error: Compile failed: " + sentence + "\n"
	if stderr != want || status != exitFailure {
		t.Errorf("a failed build exits %d and says\n%s\nwant exit %d and\n%s", status, stderr, exitFailure, want)
	}

	_, stderr, status = run(t, srv.URL, "build", "compile", "r:local.bad:0.1.0", "--json")
	encoded, _ := json.Marshal(map[string]string{"class": "", "message": whole})
	if !strings.HasSuffix(stderr, "\n"+string(encoded)+"\n") || status != exitFailure {
		t.Errorf("--json exits %d and says\n%s\nwant exit %d and the refusal whole", status, stderr, exitFailure)
	}
}
