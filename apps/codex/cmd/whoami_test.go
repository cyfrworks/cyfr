// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"reflect"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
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

// whoamiSession reads a session.whoami answer as the command reads one.
func whoamiSession(t *testing.T, answer string) ops.SessionWhoamiAnswer {
	t.Helper()
	var session ops.SessionWhoamiAnswer
	if err := json.Unmarshal([]byte(answer), &session); err != nil {
		t.Fatalf("session.whoami %s: %v", answer, err)
	}
	return session
}

// whoamiRegistry reads a registry.whoami answer as the command reads one.
func whoamiRegistry(t *testing.T, answer string) *ops.RegistryWhoamiAnswer {
	t.Helper()
	var registry ops.RegistryWhoamiAnswer
	if err := json.Unmarshal([]byte(answer), &registry); err != nil {
		t.Fatalf("registry.whoami %s: %v", answer, err)
	}
	return &registry
}

// A signed-in person's session.whoami answer, without a key.
const signedIn = `{"user_id":"usr_01a1b22b-65db-757a-bd55-ca3e66da8560","email":"alice@example.com","provider":"passkey","athanor_id":null,"platform_admin":false,"session_expires_at":null,"key_name":null,"name":"","role":"person"}`

// whoami names the namespaces whose push tokens this CYFR holds, and a
// stored row that does not open by its id, at the registry the server
// names. It claims nothing of the registry: no authentication, no role.
func TestRenderWhoami_NamesTheHeldNamespaces(t *testing.T) {
	registry := whoamiRegistry(t, `{"registry":"cyfr.run","name":null,"push_tokens":[{"namespace":"alice","label":"box","issued_at":"2026-12-01T10:00:00Z"},{"namespace":"acme.com","label":"box","issued_at":"2026-12-02T10:00:00Z"}],"damaged_credentials":[{"id":"rtk_9","status":"corrupt"}]}`)

	out := captureStdout(t, func() {
		renderWhoami("", whoamiSession(t, signedIn), registry, nil)
	})

	want := "Role: person\n" +
		"cyfr.run push tokens held here: alice, acme.com\n" +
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
	registry := whoamiRegistry(t, `{"registry":"cyfr.run","name":null,"push_tokens":[],"damaged_credentials":[]}`)

	out := captureStdout(t, func() { renderWhoami("", whoamiSession(t, signedIn), registry, nil) })

	if strings.Contains(out, "cyfr.run") || strings.Contains(out, "push tokens") || strings.Contains(out, "Registry page") {
		t.Errorf("expected no registry line and no hint, got:\n%s", out)
	}
	if !strings.Contains(out, "User ID: usr_01a1b22b-65db-757a-bd55-ca3e66da8560\n") {
		t.Errorf("expected the identity still printed, got:\n%s", out)
	}
}

// The line is labelled by the registry the server answers it is
// configured with, and nothing names cyfr.run.
func TestRenderWhoami_AnotherRegistry(t *testing.T) {
	registry := whoamiRegistry(t, `{"registry":"dir.test","name":null,"push_tokens":[{"namespace":"ada","label":null,"issued_at":"2026-12-01T10:00:00Z"}],"damaged_credentials":[]}`)

	out := captureStdout(t, func() { renderWhoami("", whoamiSession(t, signedIn), registry, nil) })

	if !strings.Contains(out, "dir.test push tokens held here: ada\n") || strings.Contains(out, "cyfr.run") {
		t.Errorf("expected the tokens held at dir.test and no cyfr.run, got:\n%s", out)
	}
}

func TestRenderWhoami_RegistryUnreachable(t *testing.T) {
	out := captureStdout(t, func() {
		renderWhoami("", whoamiSession(t, signedIn), nil, errors.New("connection refused"))
	})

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
		`{"registry":"cyfr.run","name":null,"push_tokens":[{"namespace":"alice","label":"box","issued_at":"2026-12-01T10:00:00Z"}],"damaged_credentials":[]}`,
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
		`{"user_id":"usr_0a","email":null,"provider":"api_key","athanor_id":"ath_0a","platform_admin":false,"session_expires_at":null,"key_name":"ci-runner","name":"Alice","role":"administrator"}`,
		`{"registry":"cyfr.run","name":null,"push_tokens":[],"damaged_credentials":[]}`,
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
		"address": srv.URL,
		"session": map[string]any{"user_id": "usr_0a", "email": nil, "provider": "api_key", "athanor_id": "ath_0a",
			"platform_admin": false, "session_expires_at": nil, "key_name": "ci-runner", "name": "Alice", "role": "administrator"},
		"registry": map[string]any{"registry": "cyfr.run", "name": nil, "push_tokens": []any{}, "damaged_credentials": []any{}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("whoami --json = %#v, want %#v", got, want)
	}
}

// A read is read typed in both output modes: an answer whoami cannot read,
// from either half, is the command's error with and without --json, and
// nothing of it is printed.
func TestWhoami_AnAnswerItCannotReadIsItsError(t *testing.T) {
	key := `{"user_id":"usr_0a","email":null,"provider":"api_key","athanor_id":null,"platform_admin":false,"session_expires_at":null,"key_name":"ci-runner","name":"Alice","role":"person"}`
	held := `{"registry":"cyfr.run","name":null,"push_tokens":[],"damaged_credentials":[]}`
	cases := []struct {
		name, session, registry, operation string
	}{
		{"a session without its role", strings.Replace(key, `,"role":"person"`, "", 1), held, "session.whoami"},
		{"a session with a role it does not declare", strings.Replace(key, `"role":"person"`, `"role":"owner"`, 1), held, "session.whoami"},
		{"a registry answer without its push tokens", key, `{"registry":"cyfr.run","name":null,"damaged_credentials":[]}`, "registry.whoami"},
	}
	for _, tc := range cases {
		for _, mode := range [][]string{{"whoami"}, {"whoami", "--json"}} {
			srv := newCLIServer(t, "", tc.session, tc.registry)
			out, err := runCLI(t, srv, mode...)
			want := "CYFR's answer to " + tc.operation + " is not the shape this command line reads."
			if err == nil || err.Error() != want {
				t.Errorf("%s, %v: answered %v, want %q\n%s", tc.name, mode, err, want, out)
			}
			if strings.Contains(out, "usr_0a") || strings.Contains(out, "Alice") {
				t.Errorf("%s, %v: printed the answer it could not read:\n%s", tc.name, mode, out)
			}
		}
	}
}
