// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
)

// cyfr key create's help names the permissions a key may hold and the
// ones a key made without --scope holds as Sanctum.ApiKey does, from the
// catalog ops.gen.cli renders (its --check fails when Sanctum changes and
// the catalog does not follow).
func TestKeyCreateHelpNamesSanctumsPermissions(t *testing.T) {
	usage := keyCreateCmd.Flags().Lookup("scope").Usage
	var names []string
	for _, p := range ops.KeyPermissions {
		names = append(names, p[0])
	}
	if want := "What the key may do (" + strings.Join(names, ", ") + ")"; usage != want {
		t.Errorf("--scope says %q, want %q", usage, want)
	}
	if want := "(" + strings.Join(ops.KeyDefaultPermissions, ", ") + ")"; !strings.Contains(keyCreateCmd.Long, want) {
		t.Errorf("cyfr key create --help does not name the default permissions %s:\n%s", want, keyCreateCmd.Long)
	}
}

// cyfr key revoke asks nothing of its own: at a terminal the catalog's ask
// shows the owner's sentence and wants the key's name typed, a name given
// on the command line included; a wrong one reaches nothing past the read
// of the key it names, and the right one revokes that key by its id.
func TestKeyRevoke_AtATerminalAsksForTheNameTyped(t *testing.T) {
	mark, ok := ops.Destroys["key.revoke"]
	if !ok || mark.Arg != "name" {
		t.Fatalf("key.revoke is not marked as destroying its name: %+v", mark)
	}
	term := onDestroyTerminal(t, true)
	read := contractAnswer(t, "key.get", "key", "least", map[string]any{"name": "ci", "id": "key_read"})
	srv := newCLIServer(t, "", read, read, `{"revoked":true,"name":"ci","message":"The API key ci is revoked."}`)

	term.lines <- []byte("cj")
	out, err := runCLI(t, srv, "key", "revoke", "ci")
	if err == nil || !strings.Contains(err.Error(), "Nothing was destroyed") {
		t.Fatalf("a wrong name: err = %v", err)
	}
	if !strings.Contains(out, mark.Sentence) || srv.count() != 1 || srv.arguments(0)["action"] != "get" {
		t.Fatalf("a wrong name: %d calls, printed %q", srv.count(), out)
	}

	term.lines <- []byte("ci")
	out, err = runCLI(t, srv, "key", "revoke", "ci")
	if err != nil || srv.count() != 3 {
		t.Fatalf("the right name: %d calls, err = %v", srv.count(), err)
	}
	if args := srv.arguments(2); args["action"] != "revoke" || args["name"] != "ci" || args["key_id"] != "key_read" {
		t.Errorf("revoked with %v, not the key it read", args)
	}
	if !strings.Contains(out, "The API key ci is revoked.") {
		t.Errorf("the owner's answer is not shown: %q", out)
	}
}

// With no terminal cyfr key revoke reads the key it names, revokes that key
// by its id unasked, and prints what went.
func TestKeyRevoke_WithNoTerminalPrintsWhatWent(t *testing.T) {
	onDestroyTerminal(t, false)
	read := contractAnswer(t, "key.get", "key", "least", map[string]any{"name": "ci", "id": "key_read"})
	srv := newCLIServer(t, "", read, `{"revoked":true,"name":"ci","message":"The API key ci is revoked."}`)

	out, err := runCLI(t, srv, "key", "revoke", "ci")
	if err != nil || srv.count() != 2 {
		t.Fatalf("%d calls, err = %v", srv.count(), err)
	}
	if args := srv.arguments(1); args["action"] != "revoke" || args["key_id"] != "key_read" {
		t.Errorf("revoked with %v, not the key it read", args)
	}
	for _, want := range []string{"key.revoke name ci: " + ops.Destroys["key.revoke"].Sentence, "The API key ci is revoked."} {
		if !strings.Contains(out, want) {
			t.Errorf("printed %q, want %q in it", out, want)
		}
	}
}

// The revoke names the key it read: a read of key.get this command line
// cannot read stops it, non-zero, before it revokes anything.
func TestKeyRevoke_StopsOnAReadItCannotRead(t *testing.T) {
	onDestroyTerminal(t, false)
	for _, read := range []string{
		`{"name":"ci","id":"key_read"}`,
		contractAnswer(t, "key.get", "key", "least", map[string]any{"id": 7}),
	} {
		srv := newCLIServer(t, "", read, `{"revoked":true,"name":"ci","message":"gone"}`)
		_, err := runCLI(t, srv, "key", "revoke", "ci")
		if err == nil || !strings.Contains(err.Error(), "nothing was changed") || srv.count() != 1 {
			t.Errorf("read %s: %d calls, err = %v; want a stop before the revoke", read, srv.count(), err)
		}
	}
}
