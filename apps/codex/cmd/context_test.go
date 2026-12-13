// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/config"
)

func TestValidateContextURL(t *testing.T) {
	valid := []string{
		"http://127.0.0.1:4000",
		"http://localhost:4000",
		"https://cyfr.example.com",
		"https://cyfr.corp.internal:4000",
	}
	for _, u := range valid {
		if err := validateContextURL(u); err != nil {
			t.Errorf("expected %q to be valid, got error: %v", u, err)
		}
	}

	invalid := []string{
		"ftp://example.com",
		"file:///etc/passwd",
		"notaurl",
		"https://",
		"://nohost",
	}
	for _, u := range invalid {
		if err := validateContextURL(u); err == nil {
			t.Errorf("expected %q to be rejected", u)
		}
	}
}

func TestIsLoopbackHost(t *testing.T) {
	for _, h := range []string{"localhost", "127.0.0.1", "127.0.0.53", "::1", "h-xeypbemm44chehc5.localhost", "Cyfr.LocalHost"} {
		if !isLoopbackHost(h) {
			t.Errorf("expected %q to be loopback", h)
		}
	}
	for _, h := range []string{"cyfr.example.com", "10.0.0.1", "example.org", "localhost.example.com", "evil-localhost", "localhost.evil.com"} {
		if isLoopbackHost(h) {
			t.Errorf("expected %q to be non-loopback", h)
		}
	}
}

// The first context a person adds, while none they chose is active, is the
// one later commands use; a context added after it leaves the choice alone.
func TestContextAdd_TheFirstBecomesActive(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	if _, err := runCommand(t, t.Context(), "context", "add", "oren", "http://h-oren.localhost:4050"); err != nil {
		t.Fatal(err)
	}
	if got := currentContext(t); got != "oren" {
		t.Fatalf("after the first context add the active context is %q, want oren", got)
	}
	if _, err := runCommand(t, t.Context(), "context", "add", "staging", "https://staging.example.com"); err != nil {
		t.Fatal(err)
	}
	if got := currentContext(t); got != "oren" {
		t.Errorf("a second context add made %q active, want oren kept", got)
	}
}

func currentContext(t *testing.T) string {
	t.Helper()
	cfg, err := config.Load()
	if err != nil {
		t.Fatal(err)
	}
	return cfg.CurrentContext
}

// A context added while another is active is offered as the command that
// switches to it, a command a shell runs as it is printed: a name with a
// space is quoted.
func TestContextAdd_AdvisesTheSetCommandThatRuns(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	if _, err := runCommand(t, t.Context(), "context", "add", "first", "http://127.0.0.1:4177"); err != nil {
		t.Fatal(err)
	}
	out, err := runCommand(t, t.Context(), "context", "add", "team home", "http://127.0.0.1:4182")
	if err != nil {
		t.Fatal(err)
	}
	if want := "cyfr context set 'team home'"; !strings.Contains(out, want) {
		t.Fatalf("the second add printed %q, want the advice %q", out, want)
	}
	if _, err := runCommand(t, t.Context(), "context", "set", "team home"); err != nil {
		t.Fatal(err)
	}
	if got := currentContext(t); got != "team home" {
		t.Errorf("the advised command made %q active, want team home", got)
	}
}
