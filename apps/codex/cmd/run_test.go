// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"

	"github.com/spf13/pflag"
)

// A reagent's result reaches the person exactly as CYFR wrote it: every
// JSON form the shared vector writes back (tests/fixtures/json_form.json's
// types: an accepted value's out, or the value itself where out is not
// given), an s64 or u64 past 2^53 and a float's own spelling included, is
// printed as that value, never rounded through a float.
func TestRun_ResultsCrossExactly(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "tests", "fixtures", "json_form.json"))
	if err != nil {
		t.Fatalf("read the shared vector: %v", err)
	}
	var vector struct {
		Types []struct {
			Why    string `json:"why"`
			Accept []struct {
				JSON json.RawMessage `json:"json"`
				Text string          `json:"text"`
				Out  json.RawMessage `json:"out"`
			} `json:"accept"`
		} `json:"types"`
	}
	if err := json.Unmarshal(raw, &vector); err != nil {
		t.Fatalf("decode the shared vector: %v", err)
	}

	exact := func(t *testing.T, text []byte) any {
		t.Helper()
		dec := json.NewDecoder(bytes.NewReader(text))
		dec.UseNumber()
		var v any
		if err := dec.Decode(&v); err != nil {
			t.Fatalf("decode %s: %v", text, err)
		}
		return v
	}

	cases := 0
	for _, typ := range vector.Types {
		for _, accepted := range typ.Accept {
			written := accepted.Out
			if written == nil {
				written = accepted.JSON
			}
			if written == nil {
				written = json.RawMessage(accepted.Text)
			}
			cases++
			forgetRunFlags(t)
			srv := newCLIServer(t, "", `{"status":"completed","execution_id":"exec_1","result":`+string(written)+`}`)
			out, err := runCLI(t, srv, "run", "r:local.x:1.0.0", "api#run", "--json")
			if err != nil {
				t.Fatalf("%s: cyfr run %s: %v", typ.Why, written, err)
			}
			printed, _ := exact(t, []byte(out)).(map[string]any)
			if got, want := printed["result"], exact(t, written); !reflect.DeepEqual(got, want) {
				t.Errorf("%s: the result %s was printed as %#v", typ.Why, written, got)
			}
		}
	}
	if cases == 0 {
		t.Fatal("the shared vector accepts no value")
	}
}

// A number in an answer is printed as CYFR wrote it in the key/value
// layout too: a result past 2^53 is not rounded.
func TestAnswers_NumbersPrintAsWritten(t *testing.T) {
	forgetRunFlags(t)
	srv := newCLIServer(t, "", `{"status":"completed","execution_id":"exec_1","result":9007199254740993}`)
	out, err := runCLI(t, srv, "run", "r:local.x:1.0.0", "api#run")
	if err != nil {
		t.Fatalf("cyfr run: %v", err)
	}
	if !strings.Contains(out, " 9007199254740993\n") {
		t.Errorf("the result was not printed as written:\n%s", out)
	}
}

// `cyfr run REF FUNCTION --args` asks execution.run for that function with
// those arguments, and with no --args for the function with none.
func TestRun_AsksForTheFunctionWithItsArgs(t *testing.T) {
	forgetRunFlags(t)
	srv := newCLIServer(t, "", `{"status":"completed","execution_id":"exec_1","result":"hi"}`)
	if _, err := runCLI(t, srv, "run", "r:local.http:2.0.1", "api#read", "--args", `{"url":"https://example.com"}`); err != nil {
		t.Fatalf("cyfr run: %v", err)
	}
	want := map[string]any{"action": "run", "reference": "r:local.http:2.0.1", "function": "api#read",
		"args": map[string]any{"url": "https://example.com"}}
	if name, args := srv.call(0); name != "execution" || !reflect.DeepEqual(args, want) {
		t.Fatalf("asked %s %v, want execution %v", name, args, want)
	}

	forgetRunFlags(t)
	bare := newCLIServer(t, "", `{"status":"completed","execution_id":"exec_2","result":null}`)
	if _, err := runCLI(t, bare, "run", "r:local.openai:2.0.0", "model:chat/chat@1.0.0#models"); err != nil {
		t.Fatalf("cyfr run with no --args: %v", err)
	}
	want = map[string]any{"action": "run", "reference": "r:local.openai:2.0.0", "function": "model:chat/chat@1.0.0#models"}
	if name, args := bare.call(0); name != "execution" || !reflect.DeepEqual(args, want) {
		t.Fatalf("asked %s %v, want execution %v", name, args, want)
	}
}

// `cyfr run --connection NAME` names that vault entry on the run, and
// --profile is no flag of cyfr run: refused before anything is asked.
func TestRun_NamesItsConnection(t *testing.T) {
	forgetRunFlags(t)
	srv := newCLIServer(t, "", `{"status":"completed","execution_id":"exec_1","result":"hi"}`)
	if _, err := runCLI(t, srv, "run", "r:local.http:2.0.1", "api#read", "--connection", "work-mail"); err != nil {
		t.Fatalf("cyfr run --connection: %v", err)
	}
	want := map[string]any{"action": "run", "reference": "r:local.http:2.0.1", "function": "api#read", "connection": "work-mail"}
	if name, args := srv.call(0); name != "execution" || !reflect.DeepEqual(args, want) {
		t.Fatalf("asked %s %v, want execution %v", name, args, want)
	}

	forgetRunFlags(t)
	refused := newCLIServer(t, "")
	if _, err := runCLI(t, refused, "run", "r:local.http:2.0.1", "api#read", "--profile", "default"); err == nil || refused.count() != 0 {
		t.Errorf("cyfr run --profile ran (error %v, %d requests)", err, refused.count())
	}
}

// A reference with no function and no terminal to pick one on is told to
// name it, and how to list them, before anything runs; a reference with
// no kind is refused before anything is asked.
func TestRun_NamesTheFunctionAndTheKind(t *testing.T) {
	forgetRunFlags(t)
	srv := newCLIServer(t, "")
	_, err := runCLI(t, srv, "run", "r:local.http:2.0.1", "--no-interactive")
	if err == nil || err.Error() != "Name the function to run: cyfr run <reference> <function> --args <json> (cyfr inspect r:local.http:2.0.1 lists them)" {
		t.Fatalf("a run with no function answered %v", err)
	}
	if srv.count() != 0 {
		t.Fatalf("a run with no function asked the server %d times", srv.count())
	}

	for ref, want := range map[string]string{
		"local.http:2.0.1":   "a reference begins with its kind: r: for a reagent, t: for a tincture (r:local.http:2.0.1)",
		"c:local.http:2.0.1": "c is not a kind: a reference begins with r: for a reagent or t: for a tincture (r:local.http:2.0.1)",
	} {
		forgetRunFlags(t)
		srv := newCLIServer(t, "")
		if _, err := runCLI(t, srv, "run", ref, "api#read"); err == nil || err.Error() != want {
			t.Errorf("cyfr run %s answered %v, want %q", ref, err, want)
		}
		if srv.count() != 0 {
			t.Errorf("cyfr run %s asked the server %d times", ref, srv.count())
		}
	}
}

// `cyfr run --list` asks for the running runs alone and prints them as a
// table, and says so when nothing runs.
func TestRunList_RunningOnlyAsATable(t *testing.T) {
	forgetRunFlags(t)
	srv := newCLIServer(t, "", contractAnswer(t, "execution.list", "executions", "least", map[string]any{
		"executions": []any{map[string]any{"execution_id": "exec_1", "request_id": nil, "parent_execution_id": nil,
			"reference": "r:local.math:0.1.0", "status": "running", "function": "api#run", "started_at": "2026-11-14T08:00:00Z",
			"completed_at": nil, "input": map[string]any{"a": 1}, "duration_ms": nil, "error": nil, "error_class": nil, "answered": nil,
			"visitor_id": nil, "schedule": nil}},
		"count":   1,
		"user_id": "u1",
	}))

	out, err := runCLI(t, srv, "run", "--list")
	if err != nil {
		t.Fatalf("cyfr run --list: %v", err)
	}
	if name, args := srv.call(0); name != "execution" ||
		!reflect.DeepEqual(args, map[string]any{"action": "list", "status": "running"}) {
		t.Fatalf("asked %s %v, want execution {action: list, status: running}", name, args)
	}
	want := "execution_id  reference           status   started_at\n" +
		"------------  ---------           ------   ----------\n" +
		"exec_1        r:local.math:0.1.0  running  2026-11-14T08:00:00Z\n"
	if out != want {
		t.Fatalf("printed\n%s\nwant\n%s", out, want)
	}

	forgetRunFlags(t)
	idle := newCLIServer(t, "", contractAnswer(t, "execution.list", "executions", "least", map[string]any{"user_id": "u1"}))
	if out, err := runCLI(t, idle, "run", "--list"); err != nil || out != "Nothing is running.\n" {
		t.Fatalf("an idle list printed %q (%v)", out, err)
	}
}

// An --args that is JSON but not an object is refused in words before
// anything is asked of the server.
func TestRunArgs_NotAnObjectIsRefusedInWords(t *testing.T) {
	for _, input := range []string{`[1,2]`, `"text"`, `3`, `null`} {
		forgetRunFlags(t)
		srv := newCLIServer(t, "")
		_, err := runCLI(t, srv, "run", "r:local.math:0.1.0", "api#add", "--args", input)
		if err == nil || err.Error() != "Invalid --args: it must be a JSON object" {
			t.Fatalf("--args %s answered %v", input, err)
		}
		if srv.count() != 0 {
			t.Fatalf("--args %s still asked the server %d times", input, srv.count())
		}
	}
}

// An --args with a member repeated in any object is refused, naming the
// member, before anything is asked of the server: the same text the
// server's body parser refuses.
func TestRunArgs_RepeatedMemberIsRefused(t *testing.T) {
	for input, pointer := range map[string]string{
		`{"a":1,"a":1}`:                   "/a",
		`{"x":[{"b":{"a":1,"a":2}}]}`:     "/x/0/b/a",
		`{"k/~":{},"k/~":{}}`:             "/k~1~0",
		`{"a":{"b":1},"c":{"b":1,"b":1}}`: "/c/b",
	} {
		forgetRunFlags(t)
		srv := newCLIServer(t, "")
		_, err := runCLI(t, srv, "run", "r:local.math:0.1.0", "api#add", "--args", input)
		if err == nil || err.Error() != "Invalid --args: repeated member at "+pointer {
			t.Fatalf("--args %s answered %v", input, err)
		}
		if srv.count() != 0 {
			t.Fatalf("--args %s still asked the server %d times", input, srv.count())
		}
	}

	forgetRunFlags(t)
	srv := newCLIServer(t, "")
	if _, err := runCLI(t, srv, "run", "r:local.math:0.1.0", "api#add", "--args", `{"a":1} {}`); err == nil {
		t.Fatalf("--args with text after its object was accepted")
	}
}

// An --args integer past 2^53 reaches the server as written.
func TestRunArgs_NumbersCrossExactly(t *testing.T) {
	forgetRunFlags(t)
	var mu sync.Mutex
	var bodies [][]byte
	srv := &cliServer{}
	srv.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		mu.Lock()
		bodies = append(bodies, raw)
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, `{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{}"}]}}`)
	}))
	t.Cleanup(srv.Close)

	input := `{"n":9007199254740993,"m":[-9223372036854775808,18446744073709551615],"f":0.1}`
	if _, err := runCLI(t, srv, "run", "r:local.math:0.1.0", "api#add", "--args", input); err != nil {
		t.Fatalf("cyfr run: %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(bodies) != 1 {
		t.Fatalf("asked the server %d times, want once", len(bodies))
	}
	var req struct {
		Params struct {
			Arguments struct {
				Args json.RawMessage `json:"args"`
			} `json:"arguments"`
		} `json:"params"`
	}
	if err := json.Unmarshal(bodies[0], &req); err != nil {
		t.Fatalf("unreadable request %s: %v", bodies[0], err)
	}
	want := `{"f":0.1,"m":[-9223372036854775808,18446744073709551615],"n":9007199254740993}`
	if got := string(req.Params.Arguments.Args); got != want {
		t.Fatalf("sent args %s, want %s", got, want)
	}
}

// Ctrl-C while `cyfr run` waits for its run ends the wait and says the
// run goes on, naming how to see and stop it; it exits 130.
func TestRun_CtrlCSaysTheRunGoesOn(t *testing.T) {
	forgetRunFlags(t)
	asked, ended := make(chan struct{}), make(chan struct{})
	var once sync.Once
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		once.Do(func() { close(asked) })
		select {
		case <-r.Context().Done():
		case <-ended:
		}
	}))
	// Cleanups run last first: the handler is let go before the server
	// waits for it.
	t.Cleanup(srv.Close)
	t.Cleanup(func() { close(ended) })
	t.Setenv("HOME", t.TempDir())
	t.Setenv("CYFR_TOKEN", "cyfr-test-session")

	err := interruptAt(t, asked, func(ctx context.Context) error {
		_, err := runCommand(t, ctx, "run", "r:local.math:0.1.0", "api#add", "--url", srv.URL)
		return err
	})
	wantInterrupted(t, err, "Stopped waiting. A run CYFR already started goes on: "+
		"cyfr run --list shows it, and cyfr run --cancel <id> stops it.")
}

// forgetRunFlags puts `cyfr run`'s flags back to their defaults, now and
// when t ends: cobra keeps a flag's value from one execution to the next,
// and each run here is a process of its own.
func forgetRunFlags(t *testing.T) {
	t.Helper()
	reset := func() {
		runCmd.Flags().VisitAll(func(f *pflag.Flag) {
			_ = f.Value.Set(f.DefValue)
			f.Changed = false
		})
	}
	reset()
	t.Cleanup(reset)
}
