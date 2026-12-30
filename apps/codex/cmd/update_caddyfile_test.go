// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// TestUpdateRefreshesCaddyfileAndAsksOnEdits verifies that `cyfr update`
// replaces Caddyfile like docker-compose.yml: refreshing an unmodified file
// automatically, showing differences and asking before replacing an edited one,
// keeping the previous file in the snapshot, reverting on switch failure, and
// binding the offer confirmation to Caddyfile's bytes.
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
		if !strings.Contains(out, `+ 	header X-Custom-Header "mine"`) {
			t.Errorf("update output did not show Caddyfile diff:\n%s", out)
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

	t.Run("offer confirmation binds Caddyfile bytes", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.caddyfiles = map[string]string{"0.8.0": oldCaddy, "0.9.0": newCaddy}
		s.edit("Caddyfile", oldCaddy)
		askWith(t, false, strings.NewReader(""))
		var out bytes.Buffer
		if err := runHomeUpdate(context.Background(), &out, &out, updateOptions{offer: true}); err != nil {
			t.Fatalf("offer failed: %v\n%s", err, out.String())
		}
		text := strings.TrimSuffix(out.String(), "\n")
		var shown shownChange
		if err := json.Unmarshal([]byte(text[strings.LastIndex(text, "\n")+1:]), &shown); err != nil || shown.Confirmation == "" {
			t.Fatalf("bad offer JSON %q (%v)", out.String(), err)
		}
		s.edit("Caddyfile", edited)
		out.Reset()
		err := runHomeUpdate(context.Background(), &out, &out, updateOptions{confirmed: shown.Confirmation})
		if err == nil || err.Error() != changedSinceOffer {
			t.Fatalf("confirmed update after Caddyfile edit answered %v, want %q", err, changedSinceOffer)
		}
	})
}
