// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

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
	// A run refused for an argument says Bad input, as --logs does, and the
	// runner's sentence: the argument, and the form it must take.
	sentence := "args/url: a string is text in double quotes"
	_, errOut, _ := run(t, answering(t, http.StatusOK, toolError("invalid_argument", sentence)),
		"run", "r:local.http", "api#read", "--args", `{"url":5}`)
	if want := "Error: Bad input: " + sentence + "\n"; errOut != want {
		t.Errorf("a run's bad argument wrote %q, want %q", errOut, want)
	}

	// A run that broke names its id: the command that reads its record on a
	// line of its own, and a member of the object under --json.
	broke := answering(t, http.StatusOK, `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"The reagent broke."}],`+
		`"isError":true,"_meta":{"cyfr/refusalClass":"internal","cyfr/executionId":"exec_1"}}}`)
	_, errOut, _ = run(t, broke, "run", "r:local.http", "api#read")
	if want := "Error: Failed: The reagent broke.\nIts record: cyfr run --logs exec_1\n"; errOut != want {
		t.Errorf("a run that broke wrote %q, want %q", errOut, want)
	}
	_, errOut, _ = run(t, broke, "run", "r:local.http", "api#read", "--json")
	if want := `{"class":"internal","message":"The reagent broke.","execution_id":"exec_1"}` + "\n"; errOut != want {
		t.Errorf("a run that broke wrote %q under --json, want %q", errOut, want)
	}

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

// A change that waits for a person's fresh confirmation, with no terminal to
// wait on, is a refusal as any other: its class and the sentence that says
// where to confirm it, one object under --json and those words without it.
func TestJSONPrintsAPendingConfirmationAsARefusal(t *testing.T) {
	signal, err := loadSignal(t).answer("", "")
	if err != nil {
		t.Fatal(err)
	}
	address := answering(t, http.StatusBadRequest, signal)

	_, plain, plainStatus := run(t, address, "key", "rotate", "ci", "--no-interactive")
	out, errOut, status := run(t, address, "key", "rotate", "ci", "--no-interactive", "--json")

	sentence, ok := strings.CutPrefix(plain, "Error: ")
	if !ok || !strings.HasPrefix(sentence, "Confirmation required: ") {
		t.Fatalf("without --json wrote %q", plain)
	}
	var printed struct{ Class, Message string }
	if err := json.Unmarshal([]byte(errOut), &printed); err != nil {
		t.Fatalf("--json wrote %q: %v", errOut, err)
	}
	if printed.Class != "confirmation_required" || printed.Message+"\n" != sentence {
		t.Errorf("--json wrote %+v, want confirmation_required and %q", printed, sentence)
	}
	if out != "" || status != plainStatus || status != exitFailure {
		t.Errorf("standard output %q, exit %d under --json and %d without", out, status, plainStatus)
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
		`{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"programs\":[],\"count\":0}"}]}}`)
	out, errOut, status := run(t, listed, "programs", "list", "--json")
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil || errOut != "" || status != 0 {
		t.Errorf("a success under --json wrote %q and %q (exit %d)", out, errOut, status)
	}
}

// rpcRefusal is a JSON-RPC error with code and sentence, its data data
// (none when nil).
func rpcRefusal(code int, sentence string, data any) string {
	e := map[string]any{"code": code, "message": sentence}
	if data != nil {
		e["data"] = data
	}
	body, _ := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": 1, "error": e})
	return string(body)
}

// A refusal answered as a JSON-RPC error prints the same one object under
// --json when its data names its class under CYFR's own key: the gate's,
// the key entry's and a call that carried no key. Without --json each
// prints as it did, and a class under any other key sets nothing.
func TestJSONProtocolRefusalPrintsItsClass(t *testing.T) {
	const own = "cyfr/refusalClass"
	needsKey := "Error: This command needs an API key: make one on CYFR's API Keys page and pass it with --token or CYFR_TOKEN.\n"
	for _, c := range []struct {
		why             string
		status, code    int
		data            any
		sentence, class string
		plainPrefix     string
	}{
		{"the gate's", http.StatusForbidden, -33004, map[string]any{own: "forbidden"},
			"This key may not do that", "forbidden", "Error: Failed: This key may not do that (request id cli-"},
		{"the key entry's", http.StatusUnauthorized, -33002, map[string]any{own: "unauthenticated"},
			"Invalid API key", "unauthenticated", "Error: Failed: Invalid API key (request id cli-"},
		{"no key's", http.StatusUnauthorized, -33001, map[string]any{own: "unauthenticated"},
			"Unauthorized: tool 'program' requires authentication", "unauthenticated", needsKey},
	} {
		address := answering(t, c.status, rpcRefusal(c.code, c.sentence, c.data))

		_, plain, plainStatus := run(t, address, "programs", "list")
		_, withJSON, status := run(t, address, "programs", "list", "--json")

		want, _ := json.Marshal(map[string]string{"class": c.class, "message": c.sentence})
		if withJSON != string(want)+"\n" {
			t.Errorf("%s: --json wrote %q, want %q", c.why, withJSON, string(want)+"\n")
		}
		if !strings.HasPrefix(plain, c.plainPrefix) {
			t.Errorf("%s: without --json wrote %q, want it to start %q", c.why, plain, c.plainPrefix)
		}
		if status != plainStatus || status != exitFailure {
			t.Errorf("%s: exit %d under --json and %d without, want %d", c.why, status, plainStatus, exitFailure)
		}
	}

	// Only CYFR's own key names a class: any other is no refusal's.
	elsewhere := answering(t, http.StatusForbidden,
		rpcRefusal(-33004, "Not yours", map[string]any{"class": "forbidden", "refusalClass": "forbidden"}))
	_, plain, _ := run(t, elsewhere, "programs", "list")
	_, withJSON, _ := run(t, elsewhere, "programs", "list", "--json")
	if !strings.HasPrefix(withJSON, "Error: Failed: Not yours (request id cli-") || !strings.HasPrefix(plain, "Error: Failed: Not yours") {
		t.Errorf("a class under another key: --json wrote %q, without %q", withJSON, plain)
	}
}
