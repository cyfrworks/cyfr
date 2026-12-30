// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// Every new setup writes a distinct random COMPOSE_PROJECT_NAME into .env so
// two folders with the same basename never share Compose resources.
func TestNewEnvMintsDistinctComposeProjectName(t *testing.T) {
	first, _ := newEnvFromTemplate(t)
	second, _ := newEnvFromTemplate(t)
	v1, v2 := envValuesOf(first)["COMPOSE_PROJECT_NAME"], envValuesOf(second)["COMPOSE_PROJECT_NAME"]
	pattern := regexp.MustCompile(`^cyfr-[0-9a-f]{8}$`)
	if !pattern.MatchString(v1) || !pattern.MatchString(v2) || v1 == v2 {
		t.Fatalf("COMPOSE_PROJECT_NAME values were %q and %q; want two distinct values matching %s", v1, v2, pattern)
	}
}

// A legacy folder whose .env lacks COMPOSE_PROJECT_NAME receives its folder-
// derived name at cyfr up and at cyfr update's switch (after the pre-switch
// snapshot is taken so the snapshot keeps .env as it stood before the update).
func TestLegacyFolderGetsComposeProjectNameAtUpAndUpdateSwitch(t *testing.T) {
	t.Run("cyfr up", func(t *testing.T) {
		dir := filepath.Join(t.TempDir(), "Legacy-Home")
		if err := os.Mkdir(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		t.Chdir(dir)
		const root = "0707070707070707070707070707070707070707070707070707070707070707"
		before := "CYFR_BROWSER=none\nCYFR_HOST=localhost\nCYFR_PORT=4000\nCYFR_LOCUS_RUNTIME_ROOT=" + root + "\n"
		if err := os.WriteFile(".env", []byte(before), 0o600); err != nil {
			t.Fatal(err)
		}
		changes, err := ensureEnvFileKeys(".env")
		if err != nil {
			t.Fatalf("ensureEnvFileKeys: %v", err)
		}
		values, err := access.ReadEnvValues(".env")
		if err != nil {
			t.Fatal(err)
		}
		if got := values["COMPOSE_PROJECT_NAME"]; got != "legacy-home" {
			t.Fatalf("COMPOSE_PROJECT_NAME = %q (changes %v), want legacy-home", got, changes)
		}
	})

	t.Run("cyfr update writes at switch after snapshot", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		// Strip COMPOSE_PROJECT_NAME to simulate a pre-existing legacy folder.
		legacyLines := []string{}
		for _, line := range strings.Split(strings.TrimSuffix(read(t, filepath.Join(s.project, ".env")), "\n"), "\n") {
			if strings.HasPrefix(line, "COMPOSE_PROJECT_NAME=") {
				continue
			}
			legacyLines = append(legacyLines, line)
		}
		legacyEnv := strings.Join(legacyLines, "\n") + "\n"
		s.edit(".env", legacyEnv)

		out, err := s.run(t.Context())
		if err != nil {
			t.Fatalf("update failed: %v\n%s", err, out)
		}
		snapEnv := read(t, filepath.Join(s.snapshotDir(), ".env"))
		if snapEnv != legacyEnv {
			t.Fatalf("snapshot .env was altered before the switch:\ngot:\n%s\nwant:\n%s", snapEnv, legacyEnv)
		}
		after, err := access.ReadEnvValues(filepath.Join(s.project, ".env"))
		if err != nil {
			t.Fatal(err)
		}
		want := strings.ToLower(filepath.Base(s.project))
		if got := after["COMPOSE_PROJECT_NAME"]; got != want {
			t.Fatalf("after update, COMPOSE_PROJECT_NAME = %q, want %q", got, want)
		}
	})
}

// Restoring a snapshot keeps the target folder's COMPOSE_PROJECT_NAME; the
// snapshot's name is taken only when the target folder has no .env.
func TestRestoreKeepsTargetComposeProjectNameOrTakesSnapshotsWhenAbsent(t *testing.T) {
	withProject := func(env, name string) string {
		var lines []string
		for _, line := range strings.Split(strings.TrimSuffix(env, "\n"), "\n") {
			if strings.HasPrefix(line, "COMPOSE_PROJECT_NAME=") {
				continue
			}
			lines = append(lines, line)
		}
		if name != "" {
			lines = append(lines, "COMPOSE_PROJECT_NAME="+name)
		}
		return strings.Join(lines, "\n") + "\n"
	}

	t.Run("target keeps its own project name", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.edit(".env", withProject(string(r.live), "cyfr-bbbb2222"))
		if err := os.WriteFile(filepath.Join(r.dir, ".env"), []byte(withProject(string(r.env), "cyfr-aaaa1111")), 0o600); err != nil {
			t.Fatal(err)
		}
		out, err := r.restore(false)
		if err != nil {
			t.Fatalf("restore failed: %v\n%s", err, out)
		}
		after, err := access.ReadEnvValues(filepath.Join(r.project, ".env"))
		if err != nil {
			t.Fatal(err)
		}
		if got := after["COMPOSE_PROJECT_NAME"]; got != "cyfr-bbbb2222" {
			t.Fatalf("restored COMPOSE_PROJECT_NAME = %q, want cyfr-bbbb2222", got)
		}
	})

	t.Run("legacy target keeps its folder-derived project name", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		r.edit(".env", withProject(string(r.live), ""))
		want := access.ProjectOf(r.project)
		if want == "" || want == "cyfr-aaaa1111" {
			t.Fatalf("unexpected legacy target project name %q", want)
		}
		if err := os.WriteFile(filepath.Join(r.dir, ".env"), []byte(withProject(string(r.env), "cyfr-aaaa1111")), 0o600); err != nil {
			t.Fatal(err)
		}
		out, err := r.restore(false)
		if err != nil {
			t.Fatalf("restore failed: %v\n%s", err, out)
		}
		after, err := access.ReadEnvValues(filepath.Join(r.project, ".env"))
		if err != nil {
			t.Fatal(err)
		}
		if got := after["COMPOSE_PROJECT_NAME"]; got != want {
			t.Fatalf("restored COMPOSE_PROJECT_NAME = %q, want %q", got, want)
		}
	})

	t.Run("target with no .env adopts snapshot project name", func(t *testing.T) {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		if err := os.Remove(filepath.Join(r.project, ".env")); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(r.dir, ".env"), []byte(withProject(string(r.env), "cyfr-aaaa1111")), 0o600); err != nil {
			t.Fatal(err)
		}
		out, err := r.restore(false)
		if err != nil {
			t.Fatalf("restore failed: %v\n%s", err, out)
		}
		after, err := access.ReadEnvValues(filepath.Join(r.project, ".env"))
		if err != nil {
			t.Fatal(err)
		}
		if got := after["COMPOSE_PROJECT_NAME"]; got != "cyfr-aaaa1111" {
			t.Fatalf("restored COMPOSE_PROJECT_NAME = %q, want cyfr-aaaa1111", got)
		}
	})
}
