// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/version"
)

// nextRelease has the scenario's next update go from 0.9.0, which its CYFR
// runs since the update before, to 0.10.0, a day later.
func (s *updateScenario) nextRelease() {
	s.t.Helper()
	version.Version = "0.10.0"
	images := testImages
	images.Cyfr, images.CyfrLocus = "sha256:"+strings.Repeat("1", 64), "sha256:"+strings.Repeat("2", 64)
	fetchManifest = func(ctx context.Context, v string) (*release.Manifest, error) {
		return &release.Manifest{Version: v, Images: images, SchemaFingerprint: schemaRelease}, nil
	}
	updateNow = func() time.Time { return takenAt.Add(24 * time.Hour) }
	s.editCyfr(func(cyfr map[string]any) { cyfr["image"] = "ghcr.io/cyfrworks/cyfr:0.9.0@" + digestCyfr })
	for _, name := range []string{"rpc.out", "eval.out", "schema.out"} {
		s.answer(name, strings.ReplaceAll(read(s.t, filepath.Join(s.fake, name)), "0.8.0", "0.9.0"))
	}
}

// updated runs the scenario's update, which must end well, and answers what
// it said from "Updated to release" on.
func (s *updateScenario) updated() string {
	s.t.Helper()
	out, err := s.run(context.Background())
	if err != nil {
		s.t.Fatalf("update: %v\n%s", err, out)
	}
	_, end, ok := strings.Cut(out, "\nUpdated to release ")
	if !ok {
		s.t.Fatalf("the update never says it updated:\n%s", out)
	}
	return "Updated to release " + end
}

// An update removes nothing from backups/ and no image: not the copy the
// update before it took, nor a person's, one renamed or duplicated, one from
// before copies said who took them, one whose record is no record, one with
// more in it, a folder with no record, a link or a file. Its last lines say
// how to go back, and count the copies, each a folder with a copy's record,
// with the room their own files take and none of what they link to.
func TestAnUpdateRemovesNoCopyAndNoImage(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	backups := filepath.Join(s.project, "backups")
	closing := func(updated, from, copy, held string) string {
		return "Updated to release " + updated + ".\n" +
			"To go back to release " + from + ", restore the copy this update took. That undoes everything done since, and everyone signs in and enters their Vault's credentials again:\n" +
			"  CYFR_FOLDER=" + s.project + " cyfr restore " + filepath.Join(backups, copy) + "\n" +
			backups + held + "\n" +
			"Where the CYFR app on another computer is behind, press Update app at the bottom of its window.\n" +
			"CYFR is running on release " + updated + ".\n"
	}
	if end, want := s.updated(), closing("0.9.0", "0.8.0", "20261016T120000Z", " holds 1 copy (1 MiB). No update removes it, so remove it once you do not need it."); end != want {
		t.Errorf("the first update ended on\n%s\nwant\n%s", end, want)
	}
	taken := s.snapshotDir()

	updateNow = func() time.Time { return takenAt.Add(time.Hour) }
	if out, err := s.backup(); err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	record := read(t, filepath.Join(taken, "snapshot.json"))
	duplicate := func(name, record string) {
		t.Helper()
		if err := os.CopyFS(filepath.Join(backups, name), os.DirFS(taken)); err != nil {
			t.Fatal(err)
		}
		s.edit(filepath.Join("backups", name, "snapshot.json"), record)
	}
	// Copies: beside the update's and the person's, five more.
	duplicate("before the move", record)
	duplicate("20260901T000000Z", record)
	duplicate("20260902T000000Z", strings.Replace(record, `"taken_by": "update",`, "", 1))
	duplicate("20260903T000000Z", record)
	s.edit("backups/20260903T000000Z/storage/note", "mine")
	duplicate("20260904T000000Z", record)
	outside := filepath.Join(t.TempDir(), "outside")
	if err := os.WriteFile(outside, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(outside, 64<<20); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, filepath.Join(backups, "20260904T000000Z", "linked")); err != nil {
		t.Fatal(err)
	}
	// No copies.
	duplicate("20260905T000000Z", strings.Replace(record, `"complete"`, `"taken_by": "update", "complete"`, 1))
	duplicate("20260906T000000Z", record+"my notes")
	s.edit("backups/20260907T000000Z/database", "half a copy")
	s.edit("backups/notes.txt", "what I keep here")
	if err := os.Symlink(taken, filepath.Join(backups, "20260908T000000Z")); err != nil {
		t.Fatal(err)
	}
	before := treeOf(t, backups)
	delete(before, backups)

	s.nextRelease()
	s.edit("data/compendium/big", strings.Repeat("b", 3<<20))
	if end, want := s.updated(), closing("0.10.0", "0.9.0", "20261017T120000Z", " holds 8 copies (4 MiB). No update removes them, so remove the ones you do not need."); end != want {
		t.Errorf("the second update ended on\n%s\nwant\n%s", end, want)
	}
	after := treeOf(t, backups)
	maps.DeleteFunc(after, func(path, _ string) bool { _, was := before[path]; return !was })
	if !maps.Equal(before, after) {
		t.Errorf("backups/ held\n%v\nand holds of it\n%v", before, after)
	}
	for _, call := range s.dockerLog() {
		if strings.HasPrefix(call, "image ") || strings.HasPrefix(call, "rmi ") || strings.Contains(call, "prune") {
			t.Errorf("the update ran docker %s", call)
		}
	}
}

// With storage in a bucket (S3) the copy holds none of its objects, and the
// way back says what going back undoes there.
func TestTheWayBackSaysWhatStaysInTheBucket(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"})
	want := "\nTo go back to release 0.8.0, restore the copy this update took. That undoes what was done on this computer since, while newer objects stay in your bucket, and everyone signs in and enters their Vault's credentials again:\n"
	if end := s.updated(); !strings.Contains(end, want) {
		t.Errorf("the update ended on\n%s\nwant %q in it", end, want)
	}
}

// A record with a field in it twice, under another case, or that is not one
// object is no snapshot's: cyfr restore refuses it before any docker call.
func TestARecordHoldsEachFieldOnceByItsExactName(t *testing.T) {
	for name, edit := range map[string]func(record string) string{
		"a field twice":           func(r string) string { return strings.Replace(r, "{", `{"complete": true,`, 1) },
		"a field in another case": func(r string) string { return strings.Replace(r, "{", `{"Taken_By": "update",`, 1) },
		"its only one so":         func(r string) string { return strings.Replace(r, `"complete"`, `"Complete"`, 1) },
		"a second object":         func(r string) string { return r + "{}" },
		"text after it":           func(r string) string { return r + "my notes" },
		"a list":                  func(r string) string { return "[" + r + "]" },
		"nothing":                 func(string) string { return "null" },
		"cut off":                 func(r string) string { return strings.TrimSuffix(strings.TrimSpace(r), "}") },
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, nil)
			path := filepath.Join(r.dir, "snapshot.json")
			was := read(t, path)
			if _, err := readSnapshot(r.dir); err != nil {
				t.Fatalf("the snapshot is refused as it was taken: %v", err)
			}
			if err := os.WriteFile(path, []byte(edit(was)), 0o600); err != nil {
				t.Fatal(err)
			}
			if out, err := r.restore(false); err == nil || !strings.Contains(err.Error(), "snapshot.json is not a snapshot's (") {
				t.Errorf("restore answered %v\n%s", err, out)
			}
			if calls := r.dockerLog(); len(calls) != 0 {
				t.Errorf("docker ran %q", calls)
			}
		})
	}
}
