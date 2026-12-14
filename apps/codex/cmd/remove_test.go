// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// `cyfr remove` reads what goes with the release (entry.removal), prints
// the Compendium's own sentences, and sends back exactly the
// registrations they named: run with no terminal, it removes without
// asking and still takes only what it printed.
func TestRemove_PrintsWhatGoesAndSendsWhatItPrinted(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	sentences := []string{
		"It is deleted from this athanor with its schedule nightly.",
		"Its webhook on-push is revoked, and its name is not used again.",
		"The standing answers given for it in this athanor are forgotten.",
	}
	preview := contractAnswer(t, "entry.removal", "preview", "least", map[string]any{
		"last": true,
		"related": []map[string]any{
			{"id": "sch-1", "kind": "schedule", "name": "nightly"},
			{"id": "hook-1", "kind": "webhook", "name": "on-push"},
		},
		"sentences": sentences,
	})
	deleted := contractAnswer(t, "entry.delete", "receipt", "least", map[string]any{
		"status":    "deleted",
		"reference": "r:local.x:0.2.0",
		"removed_with": []map[string]any{
			{"kind": "schedule", "name": "nightly"},
			{"kind": "webhook", "name": "on-push"},
		},
		"answers_forgotten": 2,
	})
	srv := newCLIServer(t, "", preview, deleted)

	out, err := runCLI(t, srv, "remove", "r:local.x:0.2.0")
	if err != nil {
		t.Fatalf("cyfr remove: %v\n%s", err, out)
	}

	if n := srv.count(); n != 2 {
		t.Fatalf("asked the server %d times, want 2 (the removal, then the delete)", n)
	}
	name, args := srv.call(0)
	if name != "entry" || args["action"] != "removal" || args["reference"] != "r:local.x:0.2.0" {
		t.Fatalf("first call = %s %v, want entry removal of r:local.x:0.2.0", name, args)
	}
	for _, sentence := range sentences {
		if !strings.Contains(out, sentence+"\n") {
			t.Fatalf("printed %q, want the line %q", out, sentence)
		}
	}

	name, args = srv.call(1)
	if name != "entry" || args["action"] != "delete" || args["reference"] != "r:local.x:0.2.0" {
		t.Fatalf("second call = %s %v, want entry delete of r:local.x:0.2.0", name, args)
	}
	want := map[string]any{"registrations": []any{"sch-1", "hook-1"}, "answers": true}
	if !reflect.DeepEqual(args["shown"], want) {
		t.Fatalf("delete sent shown %v, want %v", args["shown"], want)
	}
	// What it took, the standing answers it forgot among it.
	if !strings.Contains(out, "Removed 'r:local.x:0.2.0' with its schedule nightly, webhook on-push. "+
		"2 standing answers given for it were forgotten.") {
		t.Fatalf("printed %q, want what the delete took", out)
	}
}

// A version removed while another remains names nothing: the delete still
// says so, an empty list and no answers forgotten.
func TestRemove_OneOfTwoVersionsSendsNothingShown(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	sentence := "It is deleted from this athanor. Its other versions stay, and nothing else goes with it."
	preview := contractAnswer(t, "entry.removal", "preview", "least", map[string]any{
		"last": false, "related": []any{}, "sentences": []string{sentence},
	})
	deleted := contractAnswer(t, "entry.delete", "receipt", "least", map[string]any{
		"status": "deleted", "reference": "r:local.x:0.2.0", "removed_with": []any{}, "answers_forgotten": 0,
	})
	srv := newCLIServer(t, "", preview, deleted)

	out, err := runCLI(t, srv, "remove", "r:local.x:0.2.0")
	if err != nil {
		t.Fatalf("cyfr remove: %v\n%s", err, out)
	}
	if !strings.Contains(out, sentence+"\n") || !strings.Contains(out, "Removed 'r:local.x:0.2.0'.\n") {
		t.Fatalf("printed %q", out)
	}
	_, args := srv.call(1)
	want := map[string]any{"registrations": []any{}, "answers": false}
	if !reflect.DeepEqual(args["shown"], want) {
		t.Fatalf("delete sent shown %v, want %v", args["shown"], want)
	}
}

// runRemoveSplit runs the command line with args against srv and answers
// what it wrote to stdout and to stderr apart, and what Execute returned.
func runRemoveSplit(t *testing.T, srv *cliServer, args ...string) (string, string, error) {
	t.Helper()
	t.Setenv("HOME", t.TempDir())
	t.Setenv("CYFR_TOKEN", "cyfr-test-session")
	t.Cleanup(func() {
		flagJSON, flagURL, flagContext, flagNoInteractive, flagToken = false, "", "", false, ""
		rootCmd.SetArgs(nil)
	})
	removeCmd.SetContext(nil)
	rootCmd.SetContext(nil)
	rootCmd.SetArgs(append(args, "--url", srv.URL))

	origOut, origErr := os.Stdout, os.Stderr
	rOut, wOut, _ := os.Pipe()
	rErr, wErr, _ := os.Pipe()
	os.Stdout, os.Stderr = wOut, wErr
	err := Execute(t.Context())
	wOut.Close()
	wErr.Close()
	os.Stdout, os.Stderr = origOut, origErr
	stdout, _ := io.ReadAll(rOut)
	stderr, _ := io.ReadAll(rErr)
	return string(stdout), string(stderr), err
}

// Under --json the preview is still shown, on stderr, so stdout stays the
// result's JSON; the delete sends what it showed.
func TestRemove_JSONShowsThePreviewOnStderr(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	preview := `{"last":true,"related":[{"id":"hook-1","kind":"webhook","name":"on-push"}],"sentences":["It is deleted from this athanor.","Its webhook on-push is revoked, and its name is not used again.","The standing answers given for it in this athanor are forgotten."],"shares":null}`
	deleted := `{"status":"deleted","reference":"r:local.x:0.2.0","removed_with":[{"kind":"webhook","name":"on-push"}],"answers_forgotten":1}`
	srv := newCLIServer(t, "", preview, deleted)

	stdout, stderr, err := runRemoveSplit(t, srv, "remove", "r:local.x:0.2.0", "--json")
	if err != nil || srv.count() != 2 {
		t.Fatalf("calls %d, err %v, stderr %q", srv.count(), err, stderr)
	}
	want := "It is deleted from this athanor.\nIts webhook on-push is revoked, and its name is not used again.\n" +
		"The standing answers given for it in this athanor are forgotten.\n"
	if stderr != want {
		t.Fatalf("stderr %q, want the preview %q", stderr, want)
	}
	var result map[string]any
	if err := json.Unmarshal([]byte(stdout), &result); err != nil || result["status"] != "deleted" {
		t.Fatalf("stdout %q is not the result's JSON: %v", stdout, err)
	}
}

// A preview that could not be written was not shown: nothing is deleted,
// and the refusal says why, on stdout and under --json on stderr.
func TestRemove_AnUnwrittenPreviewRefusesTheDelete(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	for _, args := range [][]string{{"remove", "r:local.x:0.2.0"}, {"remove", "r:local.x:0.2.0", "--json"}} {
		preview := `{"last":true,"related":[{"id":"hook-1","kind":"webhook","name":"on-push"}],"sentences":["It is deleted from this athanor."],"shares":null}`
		srv := newCLIServer(t, "", preview, `{"status":"deleted"}`)
		// A file opened only for reading, handed as the stream: every
		// write to it fails, on every platform the command line is
		// tested on.
		path := filepath.Join(t.TempDir(), "unwritable")
		if err := os.WriteFile(path, nil, 0o600); err != nil {
			t.Fatal(err)
		}
		unwritable, err := os.Open(path)
		if err != nil {
			t.Fatal(err)
		}
		t.Setenv("HOME", t.TempDir())
		t.Setenv("CYFR_TOKEN", "cyfr-test-session")
		origOut, origErr := os.Stdout, os.Stderr
		os.Stdout, os.Stderr = unwritable, unwritable
		removeCmd.SetContext(nil)
		rootCmd.SetContext(nil)
		rootCmd.SetArgs(append(args, "--url", srv.URL))
		err = Execute(t.Context())
		os.Stdout, os.Stderr = origOut, origErr
		unwritable.Close()
		flagJSON, flagURL = false, ""
		rootCmd.SetArgs(nil)

		if srv.count() != 1 {
			t.Fatalf("%v: asked the server %d times, want only the removal read", args, srv.count())
		}
		if err == nil || !strings.Contains(err.Error(), "nothing was removed") {
			t.Fatalf("%v: err %v, want a refusal that says nothing was removed", args, err)
		}
	}
}
