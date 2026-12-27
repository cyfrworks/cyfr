// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"reflect"
	"strings"
	"testing"
)

// The registry's identity-provider probe and the personal claim are gone:
// there is no `cyfr registry probe` and no `cyfr registry claim`, since a
// person's name is taken at cyfr.run when CYFR makes them, and `cyfr
// registry claim alice` sends nothing.
func TestRegistry_HasNoProbeAndNoClaim(t *testing.T) {
	for _, name := range []string{"probe", "claim"} {
		if sub := subcommand(registryCmd, name); sub != nil {
			t.Errorf("`cyfr registry %s` is still registered: %s", name, sub.Short)
		}
	}

	srv := newCLIServer(t, "")
	if out, _ := runCLI(t, srv, "registry", "claim", "alice"); srv.count() != 0 {
		t.Errorf("cyfr registry claim alice sent %d requests:\n%s", srv.count(), out)
	}
}

// `cyfr registry discover <namespace>` asks entry.discover for that
// publisher's namespace alone, and a registry that lists nothing there
// says so in one line.
func TestRegistryDiscover_AsksByNamespace(t *testing.T) {
	srv := newCLIServer(t, "", `{"registry":"registry.cyfr.run","entries":[],"total":0}`)

	out, err := runCLI(t, srv, "registry", "discover", "alice")
	if err != nil {
		t.Fatalf("cyfr registry discover failed: %v\n%s", err, out)
	}
	if want := "registry.cyfr.run lists nothing under alice.\n"; out != want {
		t.Errorf("cyfr registry discover alice printed %q, want %q", out, want)
	}

	want := map[string]any{"action": "discover", "namespace": "alice"}
	if name, args := srv.call(0); name != "entry" || !reflect.DeepEqual(args, want) {
		t.Errorf("expected entry %v, got %s %v", want, name, args)
	}
}

// `cyfr registry whoami` says what this CYFR holds: the namespaces of its
// push tokens and a stored row that does not open, never a claim of
// authentication; holding none, it says so.
func TestRegistryWhoami_SaysWhatThisCYFRHolds(t *testing.T) {
	srv := newCLIServer(t, "",
		`{"registry":"cyfr.run","name":null,"push_tokens":[{"namespace":"alice","label":"box","issued_at":"2026-12-01T10:00:00Z"},{"namespace":"acme.com","label":"box","issued_at":"2026-12-02T10:00:00Z"}],"damaged_credentials":[{"id":"rtk_9","status":"corrupt"}]}`,
		`{"registry":"cyfr.run","name":null,"push_tokens":[],"damaged_credentials":[]}`,
	)

	out, err := runCLI(t, srv, "registry", "whoami")
	if err != nil {
		t.Fatalf("cyfr registry whoami failed: %v\n%s", err, out)
	}
	want := "cyfr.run push tokens held here: alice, acme.com\n" +
		"cyfr.run push tokens that do not open: rtk_9\n"
	if out != want {
		t.Errorf("cyfr registry whoami printed %q, want %q", out, want)
	}

	out, err = runCLI(t, srv, "registry", "whoami")
	if err != nil {
		t.Fatalf("cyfr registry whoami failed: %v\n%s", err, out)
	}
	if want := "cyfr.run push tokens held here: none\n"; out != want {
		t.Errorf("cyfr registry whoami holding none printed %q, want %q", out, want)
	}

	if name, args := srv.call(0); name != "registry" || !reflect.DeepEqual(args, map[string]any{"action": "whoami"}) {
		t.Errorf("expected registry whoami, got %s %v", name, args)
	}
}

// An answer without its push tokens is the command's error, with and
// without --json, never "push tokens held here: none".
func TestRegistryWhoami_AnAnswerWithoutItsPushTokensIsItsError(t *testing.T) {
	for _, mode := range [][]string{{"registry", "whoami"}, {"registry", "whoami", "--json"}} {
		srv := newCLIServer(t, "", `{"registry":"cyfr.run","name":null,"damaged_credentials":[]}`)
		out, err := runCLI(t, srv, mode...)
		want := "CYFR's answer to registry.whoami is not the shape this command line reads."
		if err == nil || err.Error() != want {
			t.Errorf("%v answered %v, want %q\n%s", mode, err, want, out)
		}
		if strings.Contains(out, "none") || strings.Contains(out, "cyfr.run") {
			t.Errorf("%v printed the answer it could not read:\n%s", mode, out)
		}
	}
}
