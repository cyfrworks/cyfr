// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// layRecord makes the folder name in backups/ of dir, with record as its
// snapshot.json, none for "".
func layRecord(t *testing.T, dir, name, record string) {
	t.Helper()
	at := filepath.Join(dir, snapshotsFolder, name)
	if err := os.MkdirAll(at, 0o700); err != nil {
		t.Fatal(err)
	}
	if record == "" {
		return
	}
	if err := os.WriteFile(filepath.Join(at, "snapshot.json"), []byte(record), 0o600); err != nil {
		t.Fatal(err)
	}
}

// taken is the snapshot.json of a whole snapshot of release taken at at.
func taken(release, at string) string {
	return fmt.Sprintf(`{"version":%q,"taken_at":%q,"complete":true}`, release, at)
}

// The snapshots there are, are said newest first by when they were taken, the
// newest three where they are not all asked for, and one that is not whole is
// none.
func TestTheSnapshotsAreSaidNewestFirst(t *testing.T) {
	dir := t.TempDir()
	t.Chdir(dir)
	if got, want := snapshotsSaid(true), "There is no whole snapshot in backups/ in CYFR's folder."; got != want {
		t.Errorf("with none it says %q, want %q", got, want)
	}
	layRecord(t, dir, "z-moved-here", taken("0.7.0", "2026-12-24T00:00:00Z"))
	layRecord(t, dir, "20261225T000000Z", taken("0.8.0", "2026-12-25T00:00:00Z"))
	layRecord(t, dir, "20261227T225658Z", taken("0.9.0", "2026-12-27T22:56:58Z"))
	layRecord(t, dir, "20261226T000000Z", taken("0.8.1", "2026-12-26T00:00:00Z"))
	layRecord(t, dir, "20261228T000000Z", "")
	layRecord(t, dir, "20261228T000001Z", strings.Replace(taken("0.9.0", "2026-12-28T00:00:01Z"), "true", "false", 1))
	layRecord(t, dir, "20261228T000002Z", "{")
	names := func(said string) []string {
		var got []string
		for _, line := range strings.Split(said, "\n")[1:] {
			got = append(got, strings.Fields(line)[0]+" "+strings.Fields(line)[2])
		}
		return got
	}
	all := []string{"20261227T225658Z 0.9.0,", "20261226T000000Z 0.8.1,", "20261225T000000Z 0.8.0,", "z-moved-here 0.7.0,"}
	if got := names(snapshotsSaid(true)); strings.Join(got, "|") != strings.Join(all, "|") {
		t.Errorf("it says %q, want %q", got, all)
	}
	if got := names(snapshotsSaid(false)); strings.Join(got, "|") != strings.Join(all[:3], "|") {
		t.Errorf("the newest it says are %q, want %q", got, all[:3])
	}
}

// A snapshot's name alone is the one in backups/ of CYFR's folder, wherever the
// person is; what is there by that name where they are goes first, and a path
// is what it says.
func TestASnapshotIsNamedByItsName(t *testing.T) {
	folder, here := t.TempDir(), t.TempDir()
	t.Setenv(folderVar, folder)
	t.Chdir(here)
	const name = "20261227T225658Z"
	layRecord(t, folder, name, taken("0.9.0", "2026-12-27T22:56:58Z"))
	in := filepath.Join(folder, snapshotsFolder, name)
	for typed, want := range map[string]string{name: in, "20260101T000000Z": "20260101T000000Z", "./" + name: "./" + name, in: in, "": ""} {
		if got := snapshotNamed(typed); got != want {
			t.Errorf("%q names %q, want %q", typed, got, want)
		}
	}
	if err := os.Mkdir(name, 0o700); err != nil {
		t.Fatal(err)
	}
	if got := snapshotNamed(name); got != name {
		t.Errorf("with one here %q names %q", name, got)
	}
}

// Bare, `cyfr restore` changes nothing and says how it is used and which
// snapshots there are.
func TestABareRestoreListsTheSnapshots(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	t.Setenv(folderVar, s.project)
	layRecord(t, s.project, "20261227T225658Z", taken("0.9.0", "2026-12-27T22:56:58Z"))
	err := runCommandLine(t, "restore")
	if err == nil || !strings.HasPrefix(err.Error(), "Name the snapshot to put back: cyfr restore <snapshot>. Nothing was changed.\nThe snapshots in backups/, newest first:\n  20261227T225658Z  release 0.9.0, taken at ") {
		t.Fatalf("cyfr restore answered %v", err)
	}
	s.nothingStopped()
}
