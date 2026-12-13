// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"reflect"
	"strings"
	"testing"
)

// captureStdout redirects os.Stdout+os.Stderr for the duration of fn and
// returns their combined output. Simplest way to snapshot renderWhoami
// since it writes to fmt.Println (stdout) and fmt.Fprintln(os.Stderr, ...).
func captureStdout(t *testing.T, fn func()) string {
	t.Helper()

	origStdout := os.Stdout
	origStderr := os.Stderr

	rOut, wOut, _ := os.Pipe()
	rErr, wErr, _ := os.Pipe()

	os.Stdout = wOut
	os.Stderr = wErr

	fn()

	wOut.Close()
	wErr.Close()
	os.Stdout = origStdout
	os.Stderr = origStderr

	var outBuf, errBuf bytes.Buffer
	_, _ = io.Copy(&outBuf, rOut)
	_, _ = io.Copy(&errBuf, rErr)

	return outBuf.String() + errBuf.String()
}

// whoami names the namespaces whose push tokens this CYFR holds, and a
// stored row that does not open by its id, at the registry the server
// names. It claims nothing of the registry: no authentication, no role.
func TestRenderWhoami_NamesTheHeldNamespaces(t *testing.T) {
	composed := map[string]any{
		"session": map[string]any{
			"user_id":  "usr_01a1b22b-65db-757a-bd55-ca3e66da8560",
			"email":    "alice@example.com",
			"provider": "passkey",
		},
		"registry": map[string]any{
			"registry": "cyfr.run",
			"push_tokens": []any{
				map[string]any{"namespace": "alice", "label": "box", "issued_at": "2026-12-01T10:00:00Z"},
				map[string]any{"namespace": "acme.com", "label": "box", "issued_at": "2026-12-02T10:00:00Z"},
			},
			"damaged_credentials": []any{map[string]any{"id": "rtk_9", "status": "corrupt"}},
		},
	}

	out := captureStdout(t, func() { renderWhoami(composed, nil) })

	want := "cyfr.run push tokens held here: alice, acme.com\n" +
		"cyfr.run push tokens that do not open: rtk_9\n" +
		"Provider: passkey\n" +
		"Email: alice@example.com\n" +
		"User ID: usr_01a1b22b-65db-757a-bd55-ca3e66da8560\n"
	if out != want {
		t.Errorf("whoami printed:\n%s\nwant:\n%s", out, want)
	}
	for _, claim := range []string{"authenticated", "Memberships", "name:"} {
		if strings.Contains(out, claim) {
			t.Errorf("whoami claims %q:\n%s", claim, out)
		}
	}
}

// A CYFR that holds none of the person's push tokens prints no registry
// line and points at no page: the Registry page that makes them is in dev
// mode's menu alone.
func TestRenderWhoami_HoldsNoPushToken(t *testing.T) {
	composed := map[string]any{
		"session": map[string]any{
			"user_id":  "usr_0c",
			"email":    "c@example.com",
			"provider": "passkey",
		},
		"registry": map[string]any{
			"registry":            "cyfr.run",
			"push_tokens":         []any{},
			"damaged_credentials": []any{},
		},
	}

	out := captureStdout(t, func() { renderWhoami(composed, nil) })

	if strings.Contains(out, "cyfr.run") || strings.Contains(out, "push tokens") || strings.Contains(out, "Registry page") {
		t.Errorf("expected no registry line and no hint, got:\n%s", out)
	}
	if !strings.Contains(out, "User ID: usr_0c\n") {
		t.Errorf("expected the identity still printed, got:\n%s", out)
	}
}

// The line is labelled by the registry the server answers it is
// configured with, and nothing names cyfr.run.
func TestRenderWhoami_AnotherRegistry(t *testing.T) {
	composed := map[string]any{
		"session": map[string]any{"user_id": "usr_0a", "provider": "api_key"},
		"registry": map[string]any{
			"registry":            "dir.test",
			"push_tokens":         []any{map[string]any{"namespace": "ada"}},
			"damaged_credentials": []any{},
		},
	}

	out := captureStdout(t, func() { renderWhoami(composed, nil) })

	if !strings.Contains(out, "dir.test push tokens held here: ada\n") || strings.Contains(out, "cyfr.run") {
		t.Errorf("expected the tokens held at dir.test and no cyfr.run, got:\n%s", out)
	}
}

func TestRenderWhoami_RegistryUnreachable(t *testing.T) {
	composed := map[string]any{
		"session": map[string]any{
			"user_id":  "usr_0c",
			"email":    "c@example.com",
			"provider": "passkey",
		},
		"registry_error": "connection refused",
	}

	out := captureStdout(t, func() { renderWhoami(composed, nil) })

	if !strings.Contains(out, "Registry push tokens: (not read)") || strings.Contains(out, "cyfr.run") {
		t.Errorf("expected the push tokens unread, naming no registry, got:\n%s", out)
	}
}

func TestPrettyProvider(t *testing.T) {
	cases := map[string]string{
		"passkey":       "passkey",
		"device":        "device",
		"":              "unknown",
		"unknown-thing": "unknown-thing",
	}
	for in, want := range cases {
		if got := prettyProvider(in); got != want {
			t.Errorf("prettyProvider(%q) = %q, want %q", in, got, want)
		}
	}
}

// With a key, whoami names the key, its person's name and role, and the
// address it called, before the push tokens held here; it sends the two reads and
// nothing else.
func TestWhoami_WithAKeyNamesTheKeyItsPersonAndTheAddress(t *testing.T) {
	srv := newCLIServer(t, "",
		`{"user_id":"usr_0a","email":"alice@example.com","provider":"api_key","athanor_id":"ath_0a","platform_admin":false,"session_expires_at":null,"key_name":"ci-runner","name":"Alice","role":"person"}`,
		`{"registry":"cyfr.run","push_tokens":[{"namespace":"alice","label":"box","issued_at":"2026-12-01T10:00:00Z"}],"damaged_credentials":[]}`,
	)

	out, err := runCLI(t, srv, "whoami")
	if err != nil {
		t.Fatalf("whoami: %v\n%s", err, out)
	}

	want := "Key: ci-runner\n" +
		"Name: Alice\n" +
		"Role: person\n" +
		"Address: " + srv.URL + "\n" +
		"cyfr.run push tokens held here: alice\n" +
		"Provider: api_key\n" +
		"Email: alice@example.com\n" +
		"Athanor: ath_0a\n" +
		"User ID: usr_0a\n"
	if out != want {
		t.Fatalf("whoami printed:\n%s\nwant:\n%s", out, want)
	}
	if srv.count() != 2 {
		t.Fatalf("whoami sent %d requests, want the two reads", srv.count())
	}
	if name, args := srv.call(0); name != "session" || args["action"] != "whoami" {
		t.Fatalf("first request %s %v, want session.whoami", name, args)
	}
}

// --json carries the address beside the server's answers.
func TestWhoami_JSONCarriesTheAddress(t *testing.T) {
	srv := newCLIServer(t, "",
		`{"user_id":"usr_0a","key_name":"ci-runner","name":"Alice","role":"administrator"}`,
		`{"registry":"cyfr.run","push_tokens":[],"damaged_credentials":[]}`,
	)

	out, err := runCLI(t, srv, "whoami", "--json")
	if err != nil {
		t.Fatalf("whoami --json: %v\n%s", err, out)
	}
	var got map[string]any
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatalf("whoami --json printed no JSON: %v\n%s", err, out)
	}
	want := map[string]any{
		"address":  srv.URL,
		"session":  map[string]any{"user_id": "usr_0a", "key_name": "ci-runner", "name": "Alice", "role": "administrator"},
		"registry": map[string]any{"registry": "cyfr.run", "push_tokens": []any{}, "damaged_credentials": []any{}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("whoami --json = %#v, want %#v", got, want)
	}
}
