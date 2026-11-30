// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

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
			out, err := runCLI(t, srv, "run", "r:local.x:1.0.0", "--json")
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

// A number in an answer is printed as CYFR wrote it, in a command's own
// words too: a revision past 2^53 is not rounded.
func TestAnswers_NumbersPrintAsWritten(t *testing.T) {
	srv := newCLIServer(t, "", `{"profiles":[{"profile_id":"prof_1","label":"default",`+
		`"head_state":"present","head_revision":9007199254740993}]}`)
	out, err := runCLI(t, srv, "profile", "list", "r:local.x")
	if err != nil {
		t.Fatalf("cyfr profile list: %v", err)
	}
	if !strings.Contains(out, "consent rev 9007199254740993") {
		t.Errorf("the revision was not printed as written:\n%s", out)
	}
}

// `cyfr run --list` asks for the running runs alone and prints them as a
// table, and says so when nothing runs.
func TestRunList_RunningOnlyAsATable(t *testing.T) {
	forgetRunFlags(t)
	srv := newCLIServer(t, "", `{"executions":[`+
		`{"execution_id":"exec_1","reference":"r:local.math:0.1.0","status":"running",`+
		`"started_at":"2026-11-14T08:00:00Z","input":{"a":1},"duration_ms":null}],"count":1,"user_id":"u1"}`)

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
	idle := newCLIServer(t, "", `{"executions":[],"count":0,"user_id":"u1"}`)
	if out, err := runCLI(t, idle, "run", "--list"); err != nil || out != "Nothing is running.\n" {
		t.Fatalf("an idle list printed %q (%v)", out, err)
	}
}

// An --input that is JSON but not an object is refused in words before
// anything is asked of the server.
func TestRunInput_NotAnObjectIsRefusedInWords(t *testing.T) {
	for _, input := range []string{`[1,2]`, `"text"`, `3`, `null`} {
		forgetRunFlags(t)
		srv := newCLIServer(t, "")
		_, err := runCLI(t, srv, "run", "r:local.math:0.1.0", "--input", input)
		if err == nil || err.Error() != `The input must be a JSON object, such as '{"text":"hello"}'.` {
			t.Fatalf("--input %s answered %v", input, err)
		}
		if srv.count() != 0 {
			t.Fatalf("--input %s still asked the server %d times", input, srv.count())
		}
	}
}

// An --input with a member repeated in any object is refused, naming the
// member, before anything is asked of the server: the same text the
// server's body parser refuses.
func TestRunInput_RepeatedMemberIsRefused(t *testing.T) {
	for input, pointer := range map[string]string{
		`{"a":1,"a":1}`:                   "/a",
		`{"x":[{"b":{"a":1,"a":2}}]}`:     "/x/0/b/a",
		`{"k/~":{},"k/~":{}}`:             "/k~1~0",
		`{"a":{"b":1},"c":{"b":1,"b":1}}`: "/c/b",
	} {
		forgetRunFlags(t)
		srv := newCLIServer(t, "")
		_, err := runCLI(t, srv, "run", "r:local.math:0.1.0", "--input", input)
		if err == nil || err.Error() != "Invalid JSON input: repeated member at "+pointer {
			t.Fatalf("--input %s answered %v", input, err)
		}
		if srv.count() != 0 {
			t.Fatalf("--input %s still asked the server %d times", input, srv.count())
		}
	}

	forgetRunFlags(t)
	srv := newCLIServer(t, "")
	if _, err := runCLI(t, srv, "run", "r:local.math:0.1.0", "--input", `{"a":1} {}`); err == nil {
		t.Fatalf("--input with text after its object was accepted")
	}
}

// An --input integer past 2^53 reaches the server as written.
func TestRunInput_NumbersCrossExactly(t *testing.T) {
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
	if _, err := runCLI(t, srv, "run", "r:local.math:0.1.0", "--input", input); err != nil {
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
				Input json.RawMessage `json:"input"`
			} `json:"arguments"`
		} `json:"params"`
	}
	if err := json.Unmarshal(bodies[0], &req); err != nil {
		t.Fatalf("unreadable request %s: %v", bodies[0], err)
	}
	want := `{"f":0.1,"m":[-9223372036854775808,18446744073709551615],"n":9007199254740993}`
	if got := string(req.Params.Arguments.Input); got != want {
		t.Fatalf("sent input %s, want %s", got, want)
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
		_, err := runCommand(t, ctx, "run", "r:local.math:0.1.0", "--url", srv.URL)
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
