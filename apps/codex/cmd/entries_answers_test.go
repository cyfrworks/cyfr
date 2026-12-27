// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"strings"
	"testing"
)

// The entry and build acts the command line prints, each with the
// argument list that runs it, the start of the line that says it is
// done, and that line as an answer's fields fill it.
var entryActs = []struct {
	operation, entry string
	argv             []string
	done             string
	line             func(a map[string]any) string
}{
	{"entry.create", "entry", []string{"new", "reagent", "my-api"}, "Created ",
		func(a map[string]any) string { return "Created " + a["reference"].(string) + "\n" }},
	{"entry.fork", "entry", []string{"fork", "r:acme.weather:1.0.0"}, "Forked ",
		func(a map[string]any) string {
			return "Forked " + a["forked_from"].(string) + " → " + a["reference"].(string) + "\n"
		}},
	{"entry.pull", "registry", []string{"pull", "r:acme.weather:1.0.0"}, "Pulled ",
		func(a map[string]any) string { return "Pulled " + a["entry_ref"].(string) + ".\n" }},
	{"build.compile", "compiled", []string{"build", "compile", "r:local.my-api:0.1.0"}, "Status: ",
		func(a map[string]any) string { return "Status: " + a["status"].(string) + "\n" }},
}

// Each act handed the least answer its declaration allows still says it
// is done, in the whole line its answer's fields fill.
func TestEntryActs_TheLeastAnswerShowsTheActDone(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	for _, act := range entryActs {
		forgetFlags(t, act.argv[0])
		least := contractAnswer(t, act.operation, act.entry, "least", nil)
		var answer map[string]any
		if err := json.Unmarshal([]byte(least), &answer); err != nil {
			t.Fatal(err)
		}
		srv := newCLIServer(t, "", least)
		// The output is stdout and stderr together.
		out, err := runCLI(t, srv, act.argv...)
		if err != nil || !strings.Contains(out, act.line(answer)) || strings.Contains(out, "not the shape") {
			t.Errorf("%v on the least answer: err %v, output %q, want the line %q", act.argv, err, out, act.line(answer))
		}
	}
}

// An act whose answer the command line cannot read is done all the same:
// the answer is shown once as given, one line on stderr says so, and the
// command exits 0.
func TestEntryActs_AnAnswerTheyCannotReadIsShownAndExitsZero(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	for _, act := range entryActs {
		// In both output modes.
		for _, argv := range [][]string{act.argv, append(append([]string{}, act.argv...), "--json")} {
			forgetFlags(t, act.argv[0])
			srv := newCLIServer(t, "", `{"status":"done elsewhere"}`)
			out, err := runCLI(t, srv, argv...)
			said := "cyfr: CYFR's answer to " + act.operation + " is not the shape this command line reads; shown as given."
			if err != nil || strings.Count(out, said) != 1 || strings.Count(out, "done elsewhere") != 1 ||
				strings.Contains(out, act.done) {
				t.Errorf("%v on an unreadable answer: err %v, output %q", argv, err, out)
			}
		}
	}
}

// A delete handed the least receipt says what it removed, and one whose
// receipt the command line cannot read is shown as given and exits 0.
func TestRemove_TheDeletesAnswerIsShownWhateverItsShape(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	preview := contractAnswer(t, "entry.removal", "preview", "least", nil)
	for _, tc := range []struct {
		deleted, out string
	}{
		// The least receipt took nothing with the entry and forgot one answer.
		{contractAnswer(t, "entry.delete", "receipt", "least", nil), "Removed 'r:local.x:0.2.0'. 1 standing answer given for it was forgotten.\n"},
		{`{"status":"gone"}`, "gone\ncyfr: CYFR's answer to entry.delete is not the shape this command line reads; shown as given."},
	} {
		srv := newCLIServer(t, "", preview, tc.deleted)
		out, err := runCLI(t, srv, "remove", "r:local.x:0.2.0")
		if err != nil || srv.count() != 2 || !strings.Contains(out, tc.out) {
			t.Errorf("delete answering %s: err %v, %d calls, output %q", tc.deleted, err, srv.count(), out)
		}
		// Under --json the receipt is printed once, read or not.
		srv = newCLIServer(t, "", preview, tc.deleted)
		out, err = runCLI(t, srv, "remove", "r:local.x:0.2.0", "--json")
		if err != nil || srv.count() != 2 || strings.Count(out, `"status"`) != 1 ||
			strings.Contains(tc.out, "not the shape") != strings.Contains(out, "not the shape") {
			t.Errorf("delete --json answering %s: err %v, %d calls, output %q", tc.deleted, err, srv.count(), out)
		}
	}
}

// A removal's preview the command line cannot read as entry.removal's
// answer stops cyfr remove before the delete is sent, non-zero: nothing
// goes under a preview it did not read whole.
func TestRemove_StopsOnAPreviewItCannotRead(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	for _, preview := range []string{
		// The shares' digest is required, null when none were named.
		`{"last":true,"related":[],"sentences":["It is deleted."]}`,
		// A kind of registration the declaration does not list.
		`{"last":true,"related":[{"id":"g-1","kind":"gadget","name":"g"}],"sentences":["It is deleted."],"shares":null}`,
		// The sentences are required, an empty list when nothing else goes.
		`{"last":true,"related":[],"shares":null}`,
		// What goes named, and nothing said of it: a webhook, a share.
		`{"last":true,"related":[{"id":"h-1","kind":"webhook","name":"on-push"}],"sentences":[],"shares":null}`,
		`{"last":true,"related":[{"id":"s-1","kind":"share","name":"with everyone"}],"sentences":[],"shares":"sha256:1"}`,
		// A registration without its name.
		`{"last":true,"related":[{"id":"h-1","kind":"webhook"}],"sentences":["It is deleted."],"shares":null}`,
	} {
		for _, argv := range [][]string{{"remove", "r:local.x:0.2.0"}, {"remove", "r:local.x:0.2.0", "--json"}} {
			srv := newCLIServer(t, "", preview, contractAnswer(t, "entry.delete", "receipt", "least", nil))
			_, err := runCLI(t, srv, argv...)
			if err == nil || srv.count() != 1 ||
				!strings.Contains(err.Error(), "CYFR's answer to entry.removal is not the shape this command line reads; nothing was removed.") {
				t.Errorf("%v after %s: err %v, %d calls, want the preview alone and an error", argv, preview, err, srv.count())
			}
		}
	}
}

// A read the command line prints from (a listing, a search, a publisher's
// entries, an inspection, the toolchains) that it cannot read as its
// operation's answer is the command's error, never a print of what it did
// not read, under --json as without it.
func TestEntryReads_AnAnswerTheyCannotReadIsAnError(t *testing.T) {
	for _, tc := range []struct {
		argv   []string
		answer string
	}{
		{[]string{"list"}, `{"entries":[{"entry_ref":"r:local.x:0.1.0"}],"total":1}`},
		{[]string{"search", "x"}, `{"entries":[]}`},
		{[]string{"registry", "discover", "alice"}, `{"entries":[]}`},
		{[]string{"inspect", "r:local.x:0.1.0"}, `{"entry_ref":"r:local.x:0.1.0","kind":"r"}`},
		{[]string{"build", "toolchains"}, `{"toolchains":{}}`},
		{[]string{"build", "validate", "AGFzbQ=="}, `{"reason":"not wasm"}`},
	} {
		// In both output modes.
		for _, argv := range [][]string{tc.argv, append(append([]string{}, tc.argv...), "--json")} {
			forgetFlags(t, tc.argv[0])
			_, err := runCLI(t, newCLIServer(t, "", tc.answer), argv...)
			if err == nil || !strings.Contains(err.Error(), "is not the shape this command line reads") {
				t.Errorf("%v answering %s: err %v, want the answer refused as unreadable", argv, tc.answer, err)
			}
		}
	}
}

// cyfr inspect of a version-less reference says on stderr which version
// CYFR read: the answer names what was asked (resolved_from) beside the
// entry it read (entry_ref).
func TestInspect_SaysWhichVersionCYFRResolved(t *testing.T) {
	forgetFlags(t, "inspect")
	// Cobra keeps a command's first context; this test's ends with it, and
	// the terminal helper forgets only the root's and run's.
	t.Cleanup(func() { inspectCmd.SetContext(nil) })
	answer := contractAnswer(t, "entry.inspect", "entry", "least",
		map[string]any{"entry_ref": "r:acme.weather:2.0.0", "resolved_from": "r:acme.weather"})
	out, err := runCLI(t, newCLIServer(t, "", answer), "inspect", "r:acme.weather")
	if err != nil || !strings.Contains(out, "Resolved r:acme.weather -> r:acme.weather:2.0.0") {
		t.Errorf("cyfr inspect r:acme.weather: err %v, output %q", err, out)
	}
}
