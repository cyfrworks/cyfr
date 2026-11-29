// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/link"
)

// goodEnv is an environment ConfigFromEnv takes.
func goodEnv(t *testing.T) map[string]string {
	t.Helper()
	keyText, _, err := link.Mint()
	if err != nil {
		t.Fatal(err)
	}
	return map[string]string{
		link.KeyVar:    keyText,
		link.SecretVar: strings.Repeat("ab", 32),
		link.SocketVar: "/run/cyfr-link/endpoint.sock",
		link.PortVar:   "4000",
	}
}

// A refused environment exits 2 before anything starts and names the
// variable without its value. tailcat's
// debug knob that would print the link's address is one when its value is
// a boolean, the only kind the real program gets this far with: any other
// value ends it in tailcat's start, before main (debugAddrVar's comment).
func TestRefusedEnvironment(t *testing.T) {
	good := goodEnv(t)
	keyText := good[link.KeyVar]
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
		// fail at once with 1 and reach no network (refused's comment).
		ctx, cancel := context.WithCancel(context.Background())
		cancel()
		var stderr bytes.Buffer
		if code := run(ctx, func(k string) string { return env[k] }, filepath.Join(t.TempDir(), "region"), &stderr); code != 2 {
			t.Errorf("%s: exit %d, want 2", row.name, code)
		}
		if !strings.Contains(stderr.String(), row.name) || strings.Contains(stderr.String(), keyText[8:40]) {
			t.Errorf("%s: said %q", row.name, stderr.String())
		}
	}
}

// A region file that does not hold a region's number, or cannot be read,
// exits 2 before anything starts, naming the file and that removing it
// chooses a region anew, and is left as it was: the service never chooses
// another region in its place.
func TestRefusedRegionFile(t *testing.T) {
	good := goodEnv(t)
	for _, row := range []struct{ name, content string }{
		{"empty", ""}, {"a word", "seven\n"}, {"zero", "0\n"}, {"a leading zero", "07\n"},
		{"a negative", "-3\n"}, {"two lines", "7\n8\n"}, {"a space", " 7\n"},
	} {
		dir := t.TempDir()
		path := filepath.Join(dir, "region")
		if err := os.WriteFile(path, []byte(row.content), 0o600); err != nil {
			t.Fatal(err)
		}
		refused(t, row.name, good, path, "does not hold a region's number")
		if b, _ := os.ReadFile(path); string(b) != row.content {
			t.Errorf("%s: the file now holds %q", row.name, b)
		}
	}
	// A folder in the file's place cannot be read as one.
	folder := filepath.Join(t.TempDir(), "region")
	if err := os.Mkdir(folder, 0o700); err != nil {
		t.Fatal(err)
	}
	refused(t, "a folder", good, folder, "could not be read (is a directory)")
}

func refused(t *testing.T, name string, env map[string]string, path, why string) {
	t.Helper()
	// A context already ended: were the refusal gone, the start's one
	// outside call, its fetch of tailcat.dev's relay map, fails at once
	// with 1 and reaches no network, since net/http answers a request whose
	// context has ended before it resolves or dials anything
	// (Transport.roundTrip).
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	var stderr bytes.Buffer
	if code := run(ctx, func(k string) string { return env[k] }, path, &stderr); code != 2 {
		t.Errorf("%s: exit %d, want 2: %s", name, code, stderr.String())
	}
	if said := stderr.String(); !strings.Contains(said, path+", where the link keeps its relay region, "+why) ||
		!strings.Contains(said, "removing it chooses a region anew") {
		t.Errorf("%s: said %q", name, said)
	}
}
