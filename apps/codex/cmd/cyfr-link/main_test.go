// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bytes"
	"context"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/link"
)

// A refused environment exits 2 before anything starts, prints nothing
// to standard output, and names the variable without its value.
func TestRefusedEnvironment(t *testing.T) {
	keyText, _, err := link.Mint()
	if err != nil {
		t.Fatal(err)
	}
	env := map[string]string{
		link.KeyVar:    keyText,
		link.SecretVar: "not the secret's form " + keyText[8:40],
		link.SocketVar: "/run/cyfr-link/endpoint.sock",
		link.PortVar:   "4000",
	}
	var stdout, stderr bytes.Buffer
	if code := run(context.Background(), func(k string) string { return env[k] }, &stdout, &stderr); code != 2 {
		t.Errorf("exit %d, want 2", code)
	}
	if stdout.Len() != 0 {
		t.Errorf("printed %q", stdout.String())
	}
	if !strings.Contains(stderr.String(), link.SecretVar) || strings.Contains(stderr.String(), keyText[8:40]) {
		t.Errorf("said %q", stderr.String())
	}
}
