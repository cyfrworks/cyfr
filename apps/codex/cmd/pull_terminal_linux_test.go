// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package cmd

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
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
	if err := warmPull(t.Context(), []string{image}, false, &piped, &piped); err != nil {
		t.Fatal(err)
	}
	if want := "Pulling ghcr.io/cyfrworks/cyfr-locus:0.6.1@sha256:0123456789ab…\n"; piped.String() != want {
		t.Errorf("the pull said %q, want %q", piped.String(), want)
	}
	onATerminal(t)
	if err := warmPull(t.Context(), []string{image}, false, os.Stdout, &bytes.Buffer{}); err != nil {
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
