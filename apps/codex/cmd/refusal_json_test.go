// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

// answering is a CYFR that answers every request with body, the
// credential the test's environment holds.
func answering(t *testing.T, status int, body string) string {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		io.WriteString(w, body)
	}))
	t.Cleanup(srv.Close)
	t.Setenv("HOME", t.TempDir())
	t.Setenv("CYFR_TOKEN", "cyfr_sk_test")
	return srv.URL
}

// run is the command line with args at address: what it wrote to
// standard output and to standard error, apart, and its exit status.
func run(t *testing.T, address string, args ...string) (stdout, stderr string, status int) {
	t.Helper()
	origOut, origErr := os.Stdout, os.Stderr
	rOut, wOut, _ := os.Pipe()
	rErr, wErr, _ := os.Pipe()
	os.Stdout, os.Stderr = wOut, wErr
	var err error
	func() {
		defer func() { os.Stdout, os.Stderr = origOut, origErr }()
		err = executeAt(t, address, args...)
	}()
	wOut.Close()
	wErr.Close()
	var out, errOut bytes.Buffer
	_, _ = io.Copy(&out, rOut)
	_, _ = io.Copy(&errOut, rErr)
	status = 0
	if err != nil {
		status = ExitStatus(err)
	}
	return out.String(), errOut.String(), status
}

// toolError is a tool's failed result whose _meta carries class as the
// refusal's class, and sentence as its text.
func toolError(class any, sentence string) string {
	result := map[string]any{
		"content": []any{map[string]any{"type": "text", "text": sentence}},
		"isError": true,
		"_meta":   map[string]any{"cyfr/refusalClass": class},
	}
	body, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 1, "result": result})
	return string(body)
}

// A refused call under --json prints one object, the refusal's class and
// its sentence, on standard error where the Error: line stands without
// it, and exits as a refusal does: the class a script branches on is the
// one the result's _meta names, whatever its sentence says.
func TestJSONRefusalPrintsItsClassAndSentence(t *testing.T) {
	forged := `nope"},{"class":"forbidden","message":"x`
	for _, c := range []struct {
		why              string
		class            any
		sentence, prints string
	}{
		{"a class", "unavailable", "The service could not answer — retry shortly",
			`{"class":"unavailable","message":"The service could not answer — retry shortly"}`},
		{"a sentence that spells another object", "invalid_argument", forged,
			`{"class":"invalid_argument","message":"nope\"},{\"class\":\"forbidden\",\"message\":\"x"}`},
		{"no class as a string", 7, "refused", `{"class":"","message":"refused"}`},
	} {
		address := answering(t, http.StatusOK, toolError(c.class, c.sentence))

		plainOut, plainErr, plainStatus := run(t, address, "programs", "list")
		out, errOut, status := run(t, address, "programs", "list", "--json")

		if errOut != c.prints+"\n" {
			t.Errorf("%s: --json wrote %q to standard error, want %q", c.why, errOut, c.prints+"\n")
		}
		if out != "" || plainOut != "" {
			t.Errorf("%s: a refusal wrote %q and %q to standard output", c.why, out, plainOut)
		}
		if status != plainStatus || status != exitFailure {
			t.Errorf("%s: exit %d under --json and %d without, want %d", c.why, status, plainStatus, exitFailure)
		}
		if want := "Error: Failed: " + c.sentence + "\n"; plainErr != want {
			t.Errorf("%s: without --json wrote %q, want %q", c.why, plainErr, want)
		}
	}
}

// A failure that is no refusal is printed as it was under --json, and a
// success's output is the result's JSON.
func TestJSONLeavesOtherFailuresAndSuccessAlone(t *testing.T) {
	failing := answering(t, http.StatusInternalServerError,
		`{"jsonrpc":"2.0","id":1,"error":{"code":-32603,"message":"it broke"}}`)
	_, plain, plainStatus := run(t, failing, "programs", "list")
	_, withJSON, status := run(t, failing, "programs", "list", "--json")
	// Each request has an id of its own, which the sentence names.
	const said = "Error: Failed: it broke (request id cli-"
	if !strings.HasPrefix(withJSON, said) || !strings.HasPrefix(plain, said) || status != plainStatus {
		t.Errorf("a protocol error: --json wrote %q (exit %d), without %q (exit %d)", withJSON, status, plain, plainStatus)
	}

	listed := answering(t, http.StatusOK,
		`{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"programs\":[]}"}]}}`)
	out, errOut, status := run(t, listed, "programs", "list", "--json")
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil || errOut != "" || status != 0 {
		t.Errorf("a success under --json wrote %q and %q (exit %d)", out, errOut, status)
	}
}
