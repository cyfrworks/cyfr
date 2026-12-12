// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"encoding/json"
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
	preview := mustJSON(t, map[string]any{
		"last": true,
		"related": []map[string]any{
			{"id": "sch-1", "kind": "schedule", "name": "nightly"},
			{"id": "hook-1", "kind": "webhook", "name": "on-push"},
		},
		"sentences": sentences,
	})
	deleted := mustJSON(t, map[string]any{
		"status":    "deleted",
		"reference": "r:local.x:0.2.0",
		"removed_with": []map[string]any{
			{"kind": "schedule", "name": "nightly"},
			{"kind": "webhook", "name": "on-push"},
		},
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
	if !strings.Contains(out, "Removed 'r:local.x:0.2.0' with its schedule nightly, webhook on-push.") {
		t.Fatalf("printed %q, want what the delete took", out)
	}
}

// A version removed while another remains names nothing: the delete still
// says so, an empty list and no answers forgotten.
func TestRemove_OneOfTwoVersionsSendsNothingShown(t *testing.T) {
	t.Setenv("CYFR_NO_INTERACTIVE", "1")
	sentence := "It is deleted from this athanor. Its other versions stay, and nothing else goes with it."
	preview := mustJSON(t, map[string]any{
		"last": false, "related": []any{}, "sentences": []string{sentence},
	})
	deleted := mustJSON(t, map[string]any{
		"status": "deleted", "reference": "r:local.x:0.2.0", "removed_with": []any{},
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

func mustJSON(t *testing.T, value any) string {
	t.Helper()
	raw, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}
