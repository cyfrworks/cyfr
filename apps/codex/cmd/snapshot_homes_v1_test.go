// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// On S3 storage the room a snapshot needs counts the host's state, a part
// of its own there, and the database's WAL beside the database: a backup
// whose host's state the disk has not the room for is refused before
// anything stops, naming it.
func TestABackupOnS3CountsTheHostsStateInItsRoom(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"})
	s.backupScaffold()
	s.answer("du.out", "4611686018427387904\t/app/data/host\n4611686018427387904\ttotal\n")
	out, err := s.backup()
	if err == nil || !strings.HasPrefix(err.Error(), "The snapshot needs about ") {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	if !strings.Contains(err.Error(), "(the database 4294967296.0 GiB, the host's state 4294967296.0 GiB)") {
		t.Errorf("the refusal does not count the host's state: %v", err)
	}
	reads := s.stackReads()
	for _, want := range []string{
		s.stackRun(false, "du") + " -s -c -B1 -- /app/data/cyfr.db /app/data/cyfr.db-wal",
		s.stackRun(false, "du") + " -s -c -B1 -- /app/data/host",
	} {
		if !slices.Contains(reads, want) {
			t.Errorf("the room was measured with\n%s\nwant among them\n%s", strings.Join(reads, "\n"), want)
		}
	}
	s.nothingStopped()
	s.noBackups()
}

// A restore of a configuration on S3, which writes the folders programs
// keep and the SQLite database through the stack and no storage root,
// refuses a cyfr service that names no image: every write through the
// stack runs that image.
func TestARestoreOfTheFoldersRefusesACyfrServiceWithNoImage(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"}, func(s *updateScenario) {
		keptFile(t, s.addLocus(), signIn, "token-of-the-program")
	})
	raw, err := os.ReadFile(filepath.Join(r.fake, "config.out"))
	if err != nil {
		t.Fatal(err)
	}
	var config map[string]any
	if err := json.Unmarshal(raw, &config); err != nil {
		t.Fatal(err)
	}
	config["services"].(map[string]any)["cyfr"].(map[string]any)["image"] = ""
	if raw, err = json.Marshal(config); err != nil {
		t.Fatal(err)
	}
	r.answer("config.out", string(raw))
	out, err := r.restore(false)
	if err == nil || !strings.Contains(err.Error(), "the cyfr service names no image, through which cyfr restore writes its storage") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
}

// A snapshot taken before a snapshot held the folders programs keep is
// refused by a restore of a configuration whose Locus service mounts them,
// and nothing of them is touched.
func TestARestoreRefusesASnapshotWithoutTheFoldersProgramsKeep(t *testing.T) {
	var volume string
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		volume = s.addLocus()
		keptFile(t, volume, signIn, "token-of-the-program")
	})
	path := filepath.Join(r.dir, "snapshot.json")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var m snapshotManifest
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	m.Parts = slices.DeleteFunc(m.Parts, func(p string) bool { return p == "homes" })
	if raw, err = json.Marshal(m); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(r.dir, "homes")); err != nil {
		t.Fatal(err)
	}
	keptFile(t, volume, signIn, "signed in again since")

	out, err := r.restore(false)
	if err == nil || !strings.Contains(err.Error(), "it holds none of the folders programs keep, which its Locus service mounts; it was taken before a snapshot held them") {
		t.Fatalf("restore answered %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(volume, filepath.FromSlash(signIn))); got != "signed in again since" {
		t.Errorf("the program's sign-in reads %q after the refusal", got)
	}
}
