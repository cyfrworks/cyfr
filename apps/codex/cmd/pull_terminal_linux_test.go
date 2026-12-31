// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package cmd

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// The first run's pull is one line naming the image with its digest
// short; at a terminal docker draws its progress on that terminal, and
// elsewhere it is docker's quiet pull.
func TestWarmPullShowsDockersProgressAtATerminal(t *testing.T) {
	fake := t.TempDir()
	log := filepath.Join(fake, "log")
	docker := "#!/bin/sh\nif [ -t 1 ]; then t=terminal; else t=pipe; fi\nprintf '%s %s\\n' \"$t\" \"$*\" >>\"$FAKE_PULL_LOG\"\n"
	if err := os.WriteFile(filepath.Join(fake, "docker"), []byte(docker), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", fake)
	t.Setenv("FAKE_PULL_LOG", log)
	image := "ghcr.io/cyfrworks/cyfr-locus:0.6.1@sha256:" + strings.Repeat("0123456789abcdef", 4)

	var piped bytes.Buffer
	if err := warmPull(t.Context(), imageRefs([]string{image}), false, &piped, &piped); err != nil {
		t.Fatal(err)
	}
	if want := "Pulling ghcr.io/cyfrworks/cyfr-locus:0.6.1@sha256:0123456789ab…\n"; piped.String() != want {
		t.Errorf("the pull said %q, want %q", piped.String(), want)
	}
	onATerminal(t)
	if err := warmPull(t.Context(), imageRefs([]string{image}), false, os.Stdout, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := strings.Split(strings.TrimSpace(string(raw)), "\n"), []string{"pipe pull --quiet " + image, "terminal pull " + image}; !slices.Equal(got, want) {
		t.Errorf("docker ran\n%q\nwant\n%q", got, want)
	}
}

// cyfr update's pull at a terminal hands docker no terminal: its output
// passes the redactor, which a .env value in it never gets past.
func TestUpdatesPullAtATerminalPassesTheRedactor(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("pull.exit", "1")
	onATerminal(t)
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	if err := homeStep(ctx, os.Stdout, os.Stdout); err == nil {
		t.Fatal("the update went on past a failed pull")
	}
	pulls := 0
	for _, line := range s.log() {
		if strings.HasPrefix(line, "pull ") {
			pulls++
			if strings.Contains(line, "{terminal}") {
				t.Errorf("docker's pull ran on the terminal, past the redactor: %s", line)
			}
		}
	}
	if pulls == 0 {
		t.Errorf("the update pulled nothing:\n%s", strings.Join(s.log(), "\n"))
	}
}

// cyfr restore's pull of the snapshot's image at a terminal hands docker
// no terminal either.
func TestRestoresPullAtATerminalPassesTheRedactor(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.answer("image.exit", "1")
	r.answer("pull.exit", "1")
	onATerminal(t)
	savedInput := askInput
	t.Cleanup(func() { askInput = savedInput })
	askInput = strings.NewReader(r.folderName() + "\n")
	ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
	defer cancel()
	if err := runRestore(ctx, r.dir, true, os.Stdout, os.Stdout); err == nil {
		t.Fatal("the restore went on past a failed pull")
	}
	pulled := false
	for _, line := range r.log() {
		if strings.HasPrefix(line, "pull ") {
			pulled = true
			if strings.Contains(line, "{terminal}") {
				t.Errorf("docker's pull ran on the terminal, past the redactor: %s", line)
			}
		}
	}
	if !pulled {
		t.Errorf("the restore pulled nothing:\n%s", strings.Join(r.log(), "\n"))
	}
}
