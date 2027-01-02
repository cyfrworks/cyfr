// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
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
	if got, want := snapshotsSaid(true), "There is no complete backup in backups/ in CYFR's folder."; got != want {
		t.Errorf("with none it says %q, want %q", got, want)
	}
	layRecord(t, dir, "z-moved-here", taken("0.7.0", "2026-12-24T00:00:00Z"))
	layRecord(t, dir, "20261225T000000Z", taken("0.8.0", "2026-12-25T00:00:00Z"))
	layRecord(t, dir, "20261227T225658Z", taken("0.9.0", "2026-12-27T22:56:58Z"))
	layRecord(t, dir, "20261226T000000Z", taken("0.8.1", "2026-12-26T00:00:00Z"))
	layRecord(t, dir, "20261228T000000Z", "")
	layRecord(t, dir, "20261228T000001Z", strings.Replace(taken("0.9.0", "2026-12-28T00:00:01Z"), "true", "false", 1))
	layRecord(t, dir, "20261228T000002Z", "{")
	layRecord(t, dir, "20261228T000003Z", taken("", "2026-12-28T00:00:03Z"))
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
	// An update counts the same ones.
	if got, want := copiesHeld(dir), filepath.Join(dir, snapshotsFolder)+" holds 4 backups ("; !strings.HasPrefix(got, want) {
		t.Errorf("an update says %q", got)
	}
}

// A backup whose record does not read is said as that, by the list and by the
// count: it may be a whole one, and nobody is told that there is none.
func TestABackupWhoseRecordDoesNotReadIsSaid(t *testing.T) {
	dir := t.TempDir()
	t.Chdir(dir)
	// A folder in the record's place, which no account can read as a file.
	shut := func(name string) {
		if err := os.MkdirAll(filepath.Join(dir, snapshotsFolder, name, "snapshot.json"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	shut("20261228T000000Z")
	const one = "cyfr could not read snapshot.json of 20261228T000000Z in backups/, so it cannot tell whether that is a complete backup."
	for _, said := range []string{snapshotsSaid(true), snapshotsToName(), copiesHeld(dir)} {
		if said != one {
			t.Errorf("with that one alone it says %q", said)
		}
	}
	layRecord(t, dir, "20261227T000000Z", taken("0.9.0", "2026-12-27T00:00:00Z"))
	shut("20261229T000000Z")
	const two = "\ncyfr could not read snapshot.json of 20261228T000000Z and 20261229T000000Z in backups/, so it cannot tell whether those are complete backups."
	if said := snapshotsSaid(false); !strings.Contains(said, "20261227T000000Z  release 0.9.0") || !strings.HasSuffix(said, two) {
		t.Errorf("beside a whole one it says %q", said)
	}
	if said := copiesHeld(dir); !strings.Contains(said, " holds 1 backup (") || !strings.HasSuffix(said, two) {
		t.Errorf("beside a whole one an update says %q", said)
	}
}

// Where backups/ does not read, which backups there are is not known, and neither
// the list nor the count says that there are none.
func TestBackupsThatDoNotReadAreNotNone(t *testing.T) {
	dir := t.TempDir()
	t.Chdir(dir)
	if err := os.WriteFile(snapshotsFolder, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	const unread = "cyfr cannot tell which backups there are: backups/ in CYFR's folder could not be read ("
	for _, said := range []string{snapshotsSaid(true), snapshotsToName(), copiesHeld(dir)} {
		if !strings.HasPrefix(said, unread) || strings.Contains(said, "makes one") {
			t.Errorf("it says %q", said)
		}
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

// cyfr restore with no snapshot named answers with the ones there are, the newest
// first, and how one is restored; with none, how one is made. It is an answer and no
// failure, at a terminal and with none, and it stops and changes nothing.
func TestABareRestoreListsTheSnapshots(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	t.Setenv(folderVar, s.project)
	for _, terminal := range []bool{true, false} {
		askWith(t, terminal, noInput{t})
		if err := os.RemoveAll(filepath.Join(s.project, snapshotsFolder)); err != nil {
			t.Fatal(err)
		}
		bare := func() string {
			t.Helper()
			before := treeOf(t, s.project)
			out, err := runCommand(t, t.Context(), "restore")
			if err != nil || !maps.Equal(treeOf(t, s.project), before) {
				t.Fatalf("terminal %v: cyfr restore answered %v, or changed CYFR's folder\n%s", terminal, err, out)
			}
			return out
		}
		if out, want := bare(), "There is no complete backup in backups/ in CYFR's folder. 'cyfr backup' makes one. To restore one that is elsewhere, run cyfr restore with its path.\n"; out != want {
			t.Errorf("with no backup it says %q, want %q", out, want)
		}
		layRecord(t, s.project, "20261227T225658Z", taken("0.9.0", "2026-12-27T22:56:58Z"))
		layRecord(t, s.project, "20261226T080000Z", taken("0.8.0", "2026-12-26T08:00:00Z"))
		want := "The backups in backups/, newest first:\n" +
			"  20261227T225658Z  release 0.9.0, made " + localTime(time.Date(2026, 12, 27, 22, 56, 58, 0, time.UTC)) + "\n" +
			"  20261226T080000Z  release 0.8.0, made " + localTime(time.Date(2026, 12, 26, 8, 0, 0, 0, time.UTC)) + "\n" +
			"To restore one, run cyfr restore with its name, such as:\n  " + restoreCommand("20261227T225658Z") + "\n"
		if out := bare(); out != want {
			t.Errorf("it says\n%s\nwant\n%s", out, want)
		}
	}
	s.nothingStopped()
}
