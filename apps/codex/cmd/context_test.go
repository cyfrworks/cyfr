// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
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
