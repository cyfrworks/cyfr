// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// `cyfr update` replaces Caddyfile as it does docker-compose.yml: the release's own
// without a word, one the person changed only once they have seen where and said
// yes, the one before in the snapshot; and a switch that fails puts it back.
func TestUpdateRefreshesCaddyfileAndAsksOnEdits(t *testing.T) {
	const (
		oldCaddy = "{\n\temail {$CADDY_ACME_EMAIL}\n}\n{$CYFR_HOST} {\n\theader Strict-Transport-Security \"max-age=31536000\"\n\treverse_proxy unix//run/cyfr-edge/edge.sock\n}\n"
		newCaddy = "{\n\temail {$CADDY_ACME_EMAIL}\n}\n{$CYFR_HOST} {\n\theader Strict-Transport-Security \"max-age=63072000; includeSubDomains\"\n\treverse_proxy unix//run/cyfr-edge/edge.sock\n}\n"
		edited   = "{\n\temail {$CADDY_ACME_EMAIL}\n}\n{$CYFR_HOST} {\n\theader Strict-Transport-Security \"max-age=31536000\"\n\theader X-Custom-Header \"mine\"\n\treverse_proxy unix//run/cyfr-edge/edge.sock\n}\n"
	)

	t.Run("unmodified Caddyfile is refreshed and old kept in snapshot", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", oldCaddy)
		s.chmod("Caddyfile", 0o644)
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err != nil {
			t.Fatalf("update failed: %v\n%s", err, out)
		}
		if got := read(t, filepath.Join(s.project, "Caddyfile")); got != newCaddy {
			t.Errorf("Caddyfile after update = %q, want %q", got, newCaddy)
		}
		if held := read(t, filepath.Join(s.snapshotDir(), "Caddyfile")); held != oldCaddy {
			t.Errorf("snapshot Caddyfile = %q, want %q", held, oldCaddy)
		}
		if runtime.GOOS != "windows" {
			if info, err := os.Stat(filepath.Join(s.project, "Caddyfile")); err != nil || info.Mode().Perm() != 0o644 {
				t.Errorf("Caddyfile mode = %v (%v), want 0644", info, err)
			}
		}
	})

	t.Run("edited Caddyfile refuses without terminal even with --yes", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", edited)
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "Caddyfile") || !strings.Contains(err.Error(), "--yes does not answer this question") {
			t.Fatalf("update answered %v, want Caddyfile unasked refusal\n%s", err, out)
		}
		if !strings.Contains(out, "\n  + \theader …\n") || strings.Contains(out, "mine") {
			t.Errorf("the update does not say which line differs, or says what a person set in it:\n%s", out)
		}
		s.nothingStopped()
		s.noBackups()
		if got := read(t, filepath.Join(s.project, "Caddyfile")); got != edited {
			t.Errorf("refused update modified Caddyfile: %q", got)
		}
	})

	t.Run("edited Caddyfile is replaced on yes and old kept in snapshot", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", edited)
		askWith(t, true, strings.NewReader("yes\n"))
		out, err := s.run(context.Background())
		if err != nil {
			t.Fatalf("accepted update failed: %v\n%s", err, out)
		}
		if !strings.Contains(out, "Replace Caddyfile with release 0.9.0's and update this CYFR? (yes/no)") {
			t.Errorf("prompt did not name Caddyfile:\n%s", out)
		}
		if got := read(t, filepath.Join(s.project, "Caddyfile")); got != newCaddy {
			t.Errorf("Caddyfile after accepted update = %q, want %q", got, newCaddy)
		}
		if held := read(t, filepath.Join(s.snapshotDir(), "Caddyfile")); held != edited {
			t.Errorf("snapshot Caddyfile = %q, want %q", held, edited)
		}
	})

	t.Run("failed switch after Caddyfile replacement reverts Caddyfile from snapshot", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", oldCaddy)
		// Cause switchCompose to fail after writeScaffold/switchCaddyfile by
		// modifying docker-compose.yml during the offline read.
		s.answer("eval.edit", "\n# changed during update\n")
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err == nil {
			t.Fatalf("expected switchCompose failure, got nil\n%s", out)
		}
		if got := read(t, filepath.Join(s.project, "Caddyfile")); got != oldCaddy {
			t.Errorf("Caddyfile after failed switch = %q, want reverted %q", got, oldCaddy)
		}
	})

	t.Run("changed at the question", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", oldCaddy)
		askWith(t, true, &onRead{Reader: strings.NewReader("yes\n"), then: func() { s.edit("Caddyfile", edited) }})
		var out bytes.Buffer
		err := runHomeUpdate(context.Background(), &out, &out, updateOptions{})
		if err == nil || !strings.Contains(err.Error(), "Caddyfile changed after cyfr update showed what it changes") {
			t.Fatalf("the update answered %v\n%s", err, out.String())
		}
		s.nothingStopped()
		if got := read(t, "Caddyfile"); got != edited {
			t.Errorf("Caddyfile holds %q", got)
		}
	})

	t.Run("a link to where the person keeps it", func(t *testing.T) {
		if runtime.GOOS == "windows" {
			t.Skip("a link needs a privilege on Windows")
		}
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		theirs := filepath.Join(t.TempDir(), "Caddyfile")
		if err := os.WriteFile(theirs, []byte(oldCaddy), 0o640); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(theirs, "Caddyfile"); err != nil {
			t.Fatal(err)
		}
		askWith(t, false, strings.NewReader(""))
		if out, err := s.run(context.Background()); err != nil {
			t.Fatalf("the update answered %v\n%s", err, out)
		}
		if to, err := os.Readlink("Caddyfile"); err != nil || to != theirs || read(t, theirs) != newCaddy {
			t.Errorf("Caddyfile leads to %q (%v), which holds %q", to, err, read(t, theirs))
		}
	})
}
