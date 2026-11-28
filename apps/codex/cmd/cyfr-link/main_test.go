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
// to standard output, and names the variable without its value. tailcat's
// debug knob that would print the link's address is one when its value is
// a boolean, the only kind the real program gets this far with: any other
// value ends it in tailcat's start, before main (debugAddrVar's comment).
func TestRefusedEnvironment(t *testing.T) {
	keyText, _, err := link.Mint()
	if err != nil {
		t.Fatal(err)
	}
	good := map[string]string{
		link.KeyVar:    keyText,
		link.SecretVar: strings.Repeat("ab", 32),
		link.SocketVar: "/run/cyfr-link/endpoint.sock",
		link.PortVar:   "4000",
	}
	for _, row := range []struct{ name, value string }{
		{link.SecretVar, "not the secret's form " + keyText[8:40]},
		{"TS_DEBUG_ADDR", "1"},
	} {
		env := map[string]string{row.name: row.value}
		for k, v := range good {
			if k != row.name {
				env[k] = v
			}
		}
		// A context already ended: were the refusal gone, the start would
		// fail at once with 1 and reach no network.
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		var stdout, stderr bytes.Buffer
		if code := run(ctx, func(k string) string { return env[k] }, &stdout, &stderr); code != 2 {
			t.Errorf("%s: exit %d, want 2", row.name, code)
		}
		if stdout.Len() != 0 {
			t.Errorf("%s: printed %q", row.name, stdout.String())
		}
		if !strings.Contains(stderr.String(), row.name) || strings.Contains(stderr.String(), keyText[8:40]) {
			t.Errorf("%s: said %q", row.name, stderr.String())
		}
	}
}
