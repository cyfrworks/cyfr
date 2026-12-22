// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/version"
)

// The images of the release after the scenarios' own (nextRelease).
var (
	digestNextCyfr  = "sha256:" + strings.Repeat("1", 64)
	digestNextLocus = "sha256:" + strings.Repeat("2", 64)
	digestOlder     = "sha256:" + strings.Repeat("9", 64)
	digestOldest    = "sha256:" + strings.Repeat("8", 64)
)

// nextRelease has the scenario's next update go from 0.9.0, which its CYFR
// runs since the update before, to 0.10.0, a day later.
func (s *updateScenario) nextRelease() {
	s.t.Helper()
	version.Version = "0.10.0"
	images := testImages
	images.Cyfr, images.CyfrLocus = digestNextCyfr, digestNextLocus
	fetchManifest = func(ctx context.Context, v string) (*release.Manifest, error) {
		return &release.Manifest{Version: v, Images: images, SchemaFingerprint: schemaRelease}, nil
	}
	updateNow = func() time.Time { return takenAt.Add(24 * time.Hour) }
	s.editCyfr(func(cyfr map[string]any) { cyfr["image"] = "ghcr.io/cyfrworks/cyfr:0.9.0@" + digestCyfr })
	for _, name := range []string{"rpc.out", "eval.out", "schema.out"} {
		s.answer(name, strings.ReplaceAll(read(s.t, filepath.Join(s.fake, name)), "0.8.0", "0.9.0"))
	}
	if err := os.Remove(filepath.Join(s.fake, "log")); err != nil {
		s.t.Fatal(err)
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

// copyAt puts a copy of 600 KiB into backups/name that takenBy took in this
// CYFR, whole as `cyfr update` finishes one and restored by `cyfr restore`,
// or, for "", as a cyfr before 0.6.0-alpha.24 wrote it, which records none of
// who, where and what. Its compose file names images.
func (s *updateScenario) copyAt(name, takenBy string, images ...string) string {
	s.t.Helper()
	at, err := time.Parse(snapshotFolder, name)
	if err != nil {
		s.t.Fatal(err)
	}
	compose := "services:\n"
	for i, image := range images {
		compose += fmt.Sprintf("  s%d:\n    image: %s\n", i, image)
	}
	dir := filepath.Join(s.project, "backups", name)
	for part, content := range map[string]string{
		"database": sqliteDatabase + strings.Repeat("d", 300<<10), "storage/blobs/x": strings.Repeat("x", 300<<10),
		"scaffold/configuration-guide.md": "# Configuration 0.7.0\n", "keyring": keyringVar + "='" + keyring + "'\n",
		".env": scenarioEnv + "MY_LOCUS=0.7.1\n", "compose": compose,
	} {
		s.edit(filepath.Join("backups", name, part), content)
	}
	record := snapshotManifest{Version: "0.7.0", TakenAt: at.Format(time.RFC3339), Parts: []string{"database", "storage", "scaffold", "keyring", ".env", "compose"},
		StorageAdapter: "local", Scaffold: []string{"configuration-guide.md"}, TakenBy: takenBy, Complete: true}
	if takenBy != "" {
		record.Installation = s.installation("scenarioscenario")
		if _, _, record.Contents, err = contentsOf(dir); err != nil {
			s.t.Fatal(err)
		}
	}
	s.record(dir, record)
	if _, err := readSnapshot(dir); err != nil {
		s.t.Fatal(err)
	}
	return dir
}

// record writes m as the record of the copy at dir.
func (s *updateScenario) record(dir string, m snapshotManifest) {
	s.t.Helper()
	if err := writeRecord(dir, m); err != nil {
		s.t.Fatal(err)
	}
}

// installation is the installation of a CYFR of id identity in the working
// directory on the engine the fake docker answers.
func (s *updateScenario) installation(identity string) string {
	s.t.Helper()
	e, err := openEngine(".")
	if err != nil {
		s.t.Fatal(err)
	}
	u := &updater{engine: e}
	return u.installationOf(context.Background(), identity)
}

// asked are the images the update asked docker to remove.
func (s *updateScenario) asked() []string {
	var ids []string
	for _, call := range s.dockerLog() {
		if id, ok := strings.CutPrefix(call, "image rm "); ok {
			ids = append(ids, id)
		}
	}
	return ids
}

// imageID is an image's id made of c.
func imageID(c string) string { return "sha256:" + strings.Repeat(c, 64/len(c)) }

// stoppedOnce is a context a stop ends as soon as when says so, so the stop
// lands between two steps of a removal.
type stoppedOnce struct {
	context.Context
	when func() bool
}

func (c stoppedOnce) Err() error {
	if c.when() {
		return context.Canceled
	}
	return nil
}

// in is what backups/ holds, by name.
func (s *updateScenario) in() []string {
	s.t.Helper()
	entries, err := os.ReadDir(filepath.Join(s.project, "backups"))
	if err != nil {
		s.t.Fatal(err)
	}
	var names []string
	for _, e := range entries {
		names = append(names, e.Name())
	}
	return names
}

// kept fails unless everything before held is as it was.
func kept(t *testing.T, before, after map[string]string) {
	t.Helper()
	for path, was := range before {
		if after[path] != was {
			t.Errorf("%s was %q and is %q", path, was, after[path])
		}
	}
}

// The first update that marks its copy leaves every copy from before as it
// is, an update's and a person's alike, since neither says whose it is, and
// says they are there and how big; its own copy says an update took it.
func TestTheFirstUpdateMarksItsCopyAndLeavesTheOlderOnes(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.copyAt("20260901T000000Z", "")
	s.copyAt("20260902T000000Z", "")
	backups := filepath.Join(s.project, "backups")
	before := treeOf(t, backups)
	delete(before, backups)
	want := "Updated to release 0.9.0.\n" +
		"To go back to release 0.8.0, restore the copy this update took, the one copy it keeps. That undoes everything done since, and everyone signs in and enters their Vault's credentials again:\n" +
		"  CYFR_FOLDER=" + s.project + " cyfr restore " + s.snapshotDir() + "\n" +
		backups + " holds 2 older copies (2 MiB) that may be yours or another CYFR's, so they stay. Remove the ones you do not need.\n" +
		"Where the CYFR app on another computer is behind, press Update app at the bottom of its window.\n" +
		"CYFR is running on release 0.9.0.\n"
	if end := s.updated(); end != want {
		t.Errorf("the update ended on\n%s\nwant\n%s", end, want)
	}
	kept(t, before, treeOf(t, backups))
	if m, err := readRecord(s.snapshotDir()); err != nil || m.TakenBy != "update" {
		t.Errorf("the update's copy says %q took it (%v)", m.TakenBy, err)
	}
}

// A later update removes the copy the one before it took, by that copy's own
// record, and nothing else in backups/: its own copy, a person's
// `cyfr backup`, a copy that does not say who took it, an incomplete one, a
// record that is no copy's, a link, a file.
func TestAnUpdateRemovesOnlyTheCopiesEarlierUpdatesTook(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	first := s.updated()
	if strings.Contains(first, "Removed") || strings.Contains(first, "older cop") {
		t.Errorf("the first update of a CYFR with no copy says it removed or left one:\n%s", first)
	}
	taken := s.snapshotDir()

	updateNow = func() time.Time { return takenAt.Add(time.Hour) }
	if out, err := s.backup(); err != nil {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	if m, err := readRecord(filepath.Join(s.project, "backups", "20261016T130000Z")); err != nil || m.TakenBy != "backup" {
		t.Fatalf("a person's copy says %q took it (%v)", m.TakenBy, err)
	}
	s.copyAt("20260901T000000Z", "")
	s.edit("backups/20260903T000000Z/database", "half a copy")
	s.edit("backups/notes.txt", "what I keep here")
	s.edit("backups/20261016T120000Z.log", "lines")
	elsewhere := s.copyAt("20260904T000000Z", "update")
	outside := filepath.Join(t.TempDir(), "elsewhere")
	if err := os.Rename(elsewhere, outside); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, elsewhere); err != nil {
		t.Fatal(err)
	}
	backups := filepath.Join(s.project, "backups")
	before := treeOf(t, backups)
	maps.DeleteFunc(before, func(path, _ string) bool {
		return path == backups || path == taken || strings.HasPrefix(path, taken+string(filepath.Separator))
	})
	linked := treeOf(t, outside)

	s.nextRelease()
	s.edit("data/compendium/big", strings.Repeat("b", 3<<20))
	end := s.updated()
	want := "Updated to release 0.10.0.\n" +
		"Removed the copy an earlier update took (1 MiB).\n" +
		"To go back to release 0.9.0, restore the copy this update took, the one copy it keeps. That undoes everything done since, and everyone signs in and enters their Vault's credentials again:\n" +
		"  CYFR_FOLDER=" + s.project + " cyfr restore " + filepath.Join(backups, "20261017T120000Z") + "\n" +
		backups + " holds an older copy (1 MiB) that may be yours or another CYFR's, so it stays. Remove it if you do not need it.\n" +
		"Where the CYFR app on another computer is behind, press Update app at the bottom of its window.\n" +
		"CYFR is running on release 0.10.0.\n"
	if end != want {
		t.Errorf("the update ended on\n%s\nwant\n%s", end, want)
	}
	if names := s.in(); slices.Contains(names, filepath.Base(taken)) || !slices.Contains(names, "20261017T120000Z") {
		t.Errorf("backups/ holds %v, want the first update's copy gone and the second's there", names)
	}
	kept(t, before, treeOf(t, backups))
	kept(t, linked, treeOf(t, outside))
	if _, err := readSnapshot(filepath.Join(backups, "20261017T120000Z")); err != nil {
		t.Errorf("cyfr restore refuses the copy to go back with: %v", err)
	}
}

// A copy an update took that somebody renamed or duplicated in backups/ is
// theirs: it stays as it is, counted among the copies the update tells of
// and leaves, and only the one under the name the update gave it goes.
func TestAnUpdateLeavesACopySomebodyRenamedOrDuplicated(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	backups := filepath.Join(s.project, "backups")
	if err := os.Rename(s.copyAt("20260901T000000Z", "update"), filepath.Join(backups, "before the move")); err != nil {
		t.Fatal(err)
	}
	original := s.copyAt("20260902T000000Z", "update")
	// Under a name an update gives, but not the one it gave this copy.
	if err := os.CopyFS(filepath.Join(backups, "20260903T000000Z"), os.DirFS(original)); err != nil {
		t.Fatal(err)
	}
	before := treeOf(t, backups)
	maps.DeleteFunc(before, func(path, _ string) bool { return path == backups || strings.HasPrefix(path, original) })
	end := s.updated()
	kept(t, before, treeOf(t, backups))
	if exists(original) {
		t.Errorf("the copy under the name its update gave it stays: %v", s.in())
	}
	for _, line := range []string{
		"\nRemoved the copy an earlier update took (1 MiB).\n",
		"\n" + backups + " holds 2 older copies (2 MiB) that may be yours or another CYFR's, so they stay. Remove the ones you do not need.\n",
	} {
		if !strings.Contains(end, line) {
			t.Errorf("the update's end lacks %q:\n%s", line, end)
		}
	}
}

// An update that fails, or that a signal reaches, removes no copy and no
// image, one whose release runs all the same among them.
func TestAFailedOrInterruptedUpdateRemovesNothing(t *testing.T) {
	for _, c := range []struct {
		name, signal string
		fail         func(s *updateScenario)
	}{
		{name: "the snapshot fails", fail: func(s *updateScenario) { s.edit("backups/20261016T120000Z", "a file in its place") }},
		{name: "the release does not start", fail: func(s *updateScenario) { s.answer("up.exit", "1") }},
		{name: "a service does not come up", fail: func(s *updateScenario) { s.stackAnswer(map[string]string{"locus": "running/unhealthy"}) }},
		{name: "interrupted at the pull", signal: "pull"},
		{name: "interrupted at the snapshot", signal: "link-volume"},
		{name: "interrupted at the start", signal: "up"},
		{name: "interrupted as the services come up", signal: "stack"},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			copied := s.copyAt("20260901T000000Z", "update")
			before := treeOf(t, copied)
			ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
			defer stop()
			if c.signal != "" {
				s.signalDuring(ctx, c.signal)
			} else {
				c.fail(s)
			}
			out, err := s.run(ctx)
			if c.fail != nil && err == nil {
				t.Fatalf("the update ended well:\n%s", out)
			}
			if c.signal != "" && ctx.Err() == nil {
				t.Fatal("the signal never arrived")
			}
			kept(t, before, treeOf(t, copied))
			if s.hasCall("image ") {
				t.Errorf("the update looked at the images to remove:\n%s", strings.Join(s.log(), "\n"))
			}
			if strings.Contains(out, "Removed the copy") {
				t.Errorf("the update says it removed a copy:\n%s", out)
			}
		})
	}
}

// A copy is removed only where it is provably an earlier update's of this very
// CYFR, whole and nothing else. Each of these holds something of a person's or
// may, stays byte for byte, and is counted.
func TestAnUpdateRemovesOnlyACopyItCanProveIsItsOwn(t *testing.T) {
	edited := func(change func(s *updateScenario, m *snapshotManifest)) func(*updateScenario, string) {
		return func(s *updateScenario, dir string) {
			m, err := readRecord(dir)
			if err != nil {
				s.t.Fatal(err)
			}
			change(s, &m)
			s.record(dir, m)
		}
	}
	added := func(path, content string) func(*updateScenario, string) {
		return func(s *updateScenario, dir string) {
			if err := os.WriteFile(filepath.Join(dir, path), []byte(content), 0o600); err != nil {
				s.t.Fatal(err)
			}
		}
	}
	for name, change := range map[string]func(s *updateScenario, dir string){
		"another CYFR's by its id": edited(func(s *updateScenario, m *snapshotManifest) { m.Installation = s.installation("anotheranother") }),
		"another CYFR's by its folder": edited(func(s *updateScenario, m *snapshotManifest) {
			here := s.project
			s.t.Chdir(s.t.TempDir())
			m.Installation = s.installation("scenarioscenario")
			s.t.Chdir(here)
		}),
		"another CYFR's by its Docker engine": edited(func(s *updateScenario, m *snapshotManifest) {
			s.answer("info.out", "another-engine\n")
			m.Installation = s.installation("scenarioscenario")
			if err := os.Remove(filepath.Join(s.fake, "info.out")); err != nil {
				s.t.Fatal(err)
			}
		}),
		"of no installation":  edited(func(_ *updateScenario, m *snapshotManifest) { m.Installation = "" }),
		"not complete":        edited(func(_ *updateScenario, m *snapshotManifest) { m.Complete = false }),
		"without its release": edited(func(_ *updateScenario, m *snapshotManifest) { m.Version = "" }),
		"a record that goes on": func(s *updateScenario, dir string) {
			added(recordFile, read(s.t, filepath.Join(dir, recordFile))+"my notes")(s, dir)
		},
		"a record with a note in it": func(s *updateScenario, dir string) {
			added(recordFile, strings.Replace(read(s.t, filepath.Join(dir, recordFile)), "{", `{"note":"mine",`, 1))(s, dir)
		},
		"a record that is a link": func(s *updateScenario, dir string) {
			outside := filepath.Join(s.t.TempDir(), "mine.json")
			if err := os.Rename(filepath.Join(dir, recordFile), outside); err != nil {
				s.t.Fatal(err)
			}
			if err := os.Symlink(outside, filepath.Join(dir, recordFile)); err != nil {
				s.t.Fatal(err)
			}
		},
		"only its record": func(s *updateScenario, dir string) {
			m, err := readRecord(dir)
			if err != nil {
				s.t.Fatal(err)
			}
			if err := os.RemoveAll(dir); err != nil {
				s.t.Fatal(err)
			}
			s.edit(filepath.Join("backups", filepath.Base(dir), "note"), "mine")
			s.record(dir, m)
		},
		"a file beside its parts":      added("note", "mine"),
		"a file in its storage":        added("storage/blobs/note", "mine"),
		"a file of its storage edited": added("storage/blobs/x", "mine"),
		"a part gone": func(s *updateScenario, dir string) {
			if err := os.Remove(filepath.Join(dir, "storage", "blobs", "x")); err != nil {
				s.t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			dir, own := s.copyAt("20260901T000000Z", "update"), s.copyAt("20260902T000000Z", "update")
			change(s, dir)
			before := treeOf(t, dir)
			end := s.updated()
			kept(t, before, treeOf(t, dir))
			if exists(own) {
				t.Error("the copy beside it, whole and this CYFR's own, stays")
			}
			if !strings.Contains(end, "holds an older copy (") {
				t.Errorf("the update does not say the copy stays:\n%s", end)
			}
		})
	}
}

// Two CYFRs that keep their copies in one folder each remove their own alone,
// as each update took them.
func TestTwoCYFRsInOneBackupsFolderRemoveTheirOwnAlone(t *testing.T) {
	shared := t.TempDir()
	update := func(id string) string {
		var end string
		t.Run(id, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), map[string]string{"CYFR_INSTANCE_ID": id})
			s.backupScaffold()
			if err := os.Symlink(shared, "backups"); err != nil {
				t.Fatal(err)
			}
			at := takenAt.Add(time.Duration(len(s.in())) * time.Hour)
			updateNow = func() time.Time { return at }
			end = s.updated()
		})
		return end
	}
	for _, id := range []string{"aaaaaaaabbbbbbbb", "ccccccccdddddddd"} {
		if end := update(id); strings.Contains(end, "Removed") {
			t.Errorf("the update of %s removed another CYFR's copy:\n%s", id, end)
		}
	}
	entries, err := os.ReadDir(shared)
	if err != nil || len(entries) != 3 {
		t.Errorf("the folder holds %v (%v), want both copies and .gitignore", entries, err)
	}
}

// A record that cannot be read tells nothing of its folder: the update names
// it, and says nothing of a folder with no record at all.
func TestAnUpdateSaysWhichCopyItCouldNotCheck(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads what nobody may")
	}
	s := newUpdateScenario(t, shippedCompose(t), nil)
	dir := s.copyAt("20260901T000000Z", "update")
	s.edit("backups/mine/note", "mine")
	record := filepath.Join(dir, "snapshot.json")
	if err := os.Chmod(record, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(record, 0o600) })
	end := s.updated()
	if line := "\nThe copy " + dir + " could not be checked (open " + record + ": permission denied), so it stays.\n"; !strings.Contains(end, line) || strings.Contains(end, "mine") {
		t.Errorf("the update ended on\n%s\nwant %q in it and nothing of the folder without a record", end, line)
	}
	if !exists(filepath.Join(dir, "database")) {
		t.Error("the copy is gone")
	}
}

// A copy that cannot be removed whole fails nothing: the update ends well,
// says which and why, and removes the others. What is left of it is never
// restored, and no later update removes it, since it proves nothing any more.
func TestACopyThatCannotBeRemovedFailsNothing(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes from a folder nobody may write")
	}
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	stuck, other := s.copyAt("20260901T000000Z", "update"), s.copyAt("20260902T000000Z", "update")
	held := filepath.Join(stuck, "storage", "blobs")
	if err := os.Chmod(held, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(held, 0o700) })
	end := s.updated()
	for _, line := range []string{
		"\nRemoved the copy an earlier update took (1 MiB).\n",
		"\nThe copy " + stuck + ", which an earlier update took, could not be removed whole (",
		" storage/blobs/x: permission denied). Remove what is left of it.\n",
	} {
		if !strings.Contains(end, line) {
			t.Errorf("the update's end lacks %q:\n%s", line, end)
		}
	}
	if exists(other) || !exists(filepath.Join(held, "x")) {
		t.Errorf("backups/ holds %v", s.in())
	}
	if _, err := readSnapshot(stuck); err == nil || !strings.Contains(err.Error(), "does not say complete") {
		t.Errorf("a copy part removed is restored (%v)", err)
	}

	if err := os.Chmod(held, 0o700); err != nil {
		t.Fatal(err)
	}
	s.nextRelease()
	if end := s.updated(); !strings.Contains(end, "\nRemoved the copy an earlier update took (") || !strings.Contains(end, "holds an older copy (") || !exists(stuck) {
		t.Errorf("the next update left %v:\n%s", s.in(), end)
	}
}

// Of the images on this machine an update removes those a copy it has just
// removed names, a variable read with that copy's own .env, and of those
// neither one the running stack names nor one its own copy needs to go back,
// each by id and never by force: one a container uses stays, as does one that
// has a name of somebody's own, and one Docker cannot remove is said and fails
// nothing. An older CYFR image no removed copy names
// may be another CYFR's and is left alone.
func TestAnUpdateRemovesOnlyTheImagesItsRemovedCopiesNamed(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	digest := func(c string) string { return imageID(c + "0") }
	cyfr := func(v, c string) string { return "ghcr.io/cyfrworks/cyfr:" + v + "@" + digest(c) }
	s.copyAt("20260901T000000Z", "update", cyfr("0.7.1", "1"), "ghcr.io/cyfrworks/cyfr-locus:${MY_LOCUS}", "ghcr.io/cyfrworks/cyfr-enterprise@"+digest("2"),
		"caddy:2.10-alpine@"+digest("3"), "ghcr.io/cyfrworks/cyfr:"+testVersion+"@"+digestCyfr, "ghcr.io/cyfrworks/cyfr-locus:latest")
	s.copyAt("20260902T000000Z", "update", cyfr("0.7.2", "4"), cyfr("0.7.3", "5"), cyfr("0.7.4", "6"), cyfr("0.7.5", "7"))
	s.answer("image-ls.out", strings.Join([]string{
		// The release that runs, and the one the copy goes back to.
		imageID("a1") + " ghcr.io/cyfrworks/cyfr <none> " + digestCyfr,
		imageID("a2") + " ghcr.io/cyfrworks/cyfr-locus latest " + digestOlder,
		// Named by a copy removed.
		imageID("b1") + " ghcr.io/cyfrworks/cyfr 0.7.1 " + digest("1"),
		imageID("b2") + " ghcr.io/cyfrworks/cyfr-locus 0.7.1 " + digestOlder,
		imageID("b3") + " ghcr.io/cyfrworks/cyfr-enterprise <none> " + digest("2"),
		imageID("b4") + " ghcr.io/cyfrworks/cyfr <none> " + digest("4"),
		imageID("b5") + " ghcr.io/cyfrworks/cyfr <none> " + digest("5"),
		imageID("b6") + " ghcr.io/cyfrworks/cyfr <none> " + digest("6"),
		imageID("b6") + " registry.example.com/mine <none> <none>",
		imageID("b7") + " ghcr.io/cyfrworks/cyfr <none> " + digest("7"),
		imageID("b7") + " ghcr.io/cyfrworks/cyfr mine " + digest("7"),
		// Not CYFR's, though a copy removed names it.
		imageID("c1") + " caddy 2.10-alpine " + digest("3"),
		// CYFR's, which no copy removed names: another CYFR's here.
		imageID("d1") + " ghcr.io/cyfrworks/cyfr 0.6.0 " + digestOldest,
		imageID("d2") + " ghcr.io/cyfrworks/cyfr-locus <none> " + digestOldest,
		imageID("d3") + " <none> <none> <none>",
	}, "\n")+"\n")
	s.answer("image-rm-"+imageID("b4")+".err", "Error response from daemon: conflict: unable to delete b4b4b4b4b4b4 (cannot be forced) - image is being used by running container 0ce0c0ff4d64\n")
	s.answer("image-rm-"+imageID("b5")+".err", "Error response from daemon: open /var/lib/docker/tmp: no space left on device\n")
	end := s.updated()
	if want := []string{imageID("b1"), imageID("b2"), imageID("b3"), imageID("b4"), imageID("b5")}; !slices.Equal(s.asked(), want) {
		t.Errorf("the update asked to remove %q, want %q", s.asked(), want)
	}
	for _, line := range []string{
		"\nRemoved the 2 copies earlier updates took (2 MiB) and 3 CYFR images no longer needed (up to 1.5 GiB).\n",
		"\nCYFR's image " + imageID("b5") + ", of an older release, could not be removed (docker image rm exited 1: Error response from daemon: open /var/lib/docker/tmp: no space left on device).\n",
	} {
		if !strings.Contains(end, line) {
			t.Errorf("the update's end lacks %q:\n%s", line, end)
		}
	}
	if strings.Contains(end, imageID("b4")) {
		t.Errorf("the update names an image a container uses:\n%s", end)
	}
}

// Going back never needs a download: an image this update's own copy names
// stays, though a copy removed names it too, by a variable read with the
// settings that copy saved, by an override file it starts beside, and where
// what it names cannot be told for certain no image goes at all.
func TestAnUpdateKeepsEveryImageItsCopyNeedsToGoBack(t *testing.T) {
	const ref = "ghcr.io/cyfrworks/cyfr-locus:"
	named := func(image string) func(s *updateScenario) {
		return func(s *updateScenario) {
			compose := strings.Replace(string(shippedCompose(s.t)), "image: "+ref+"latest", "image: "+image, 1)
			s.edit("docker-compose.yml", compose)
			s.composes = map[string]string{"0.8.0": compose}
		}
	}
	for name, c := range map[string]struct {
		set  func(s *updateScenario)
		says string
	}{
		"its compose file names it":          {set: named(ref + "0.7.1")},
		"by a variable .env assigns":         {set: named(ref + "${MY_LOCUS}")},
		"by a variable .env does not assign": {named(ref + "${ELSEWHERE}"), "access: .env does not assign ELSEWHERE"},
		"by a variable with another default": {named(ref + "${ELSEWHERE:-0.7.2}"), "access: .env does not assign ELSEWHERE"},
		"by a variable .env assigns nothing": {named(ref + "${BLANK}"), "has a blank in it"},
		"its override file names it": {set: func(s *updateScenario) {
			s.edit("docker-compose.override.yml", "services:\n  locus:\n    image: "+ref+"0.7.1\n")
		}},
		"its override file includes others": {func(s *updateScenario) {
			s.edit("docker-compose.override.yml", "include:\n  - other.yml\n")
		}, "docker-compose.override.yml includes other files"},
		"its override file extends another": {func(s *updateScenario) {
			s.edit("docker-compose.override.yml", "services:\n  locus:\n    extends: {file: other.yml, service: locus}\n")
		}, "the service locus in docker-compose.override.yml extends one of another file"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.edit(".env", scenarioEnv+"MY_LOCUS=0.7.1\nBLANK=\n")
			t.Setenv("MY_LOCUS", "0.7.3")
			t.Setenv("ELSEWHERE", "0.7.1")
			c.set(s)
			askWith(t, true, strings.NewReader("yes\n"))
			gone := s.copyAt("20260901T000000Z", "update", ref+"0.7.1", "ghcr.io/cyfrworks/cyfr:0.7.1")
			s.answer("image-ls.out", imageID("b1")+" ghcr.io/cyfrworks/cyfr-locus 0.7.1 <none>\n"+imageID("b2")+" ghcr.io/cyfrworks/cyfr 0.7.1 <none>\n")
			end := s.updated()
			want := []string{imageID("b2")}
			if c.says != "" {
				want = nil
				if !strings.Contains(end, "\nWhich CYFR images are still needed could not be read (") || !strings.Contains(end, c.says+"), so those of older releases stay.\n") {
					t.Errorf("the update does not say why no image went (%q):\n%s", c.says, end)
				}
			}
			if exists(gone) || !slices.Equal(s.asked(), want) {
				t.Errorf("the update asked to remove %q, want %q; the copy that named them is there: %v\n%s", s.asked(), want, exists(gone), end)
			}
		})
	}
}

// A copy removed whose images cannot be told keeps them on the machine, and
// the update says so.
func TestARemovedCopysImagesThatCannotBeToldStay(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	dir := s.copyAt("20260901T000000Z", "update", "ghcr.io/cyfrworks/cyfr:0.7.1", "ghcr.io/cyfrworks/cyfr-locus:${ELSEWHERE}")
	s.answer("image-ls.out", imageID("b1")+" ghcr.io/cyfrworks/cyfr 0.7.1 <none>\n")
	end := s.updated()
	if exists(dir) || len(s.asked()) != 0 || !strings.Contains(end, "\nThe CYFR images the copy "+dir+" named could not be read (") {
		t.Errorf("the copy is there: %v, the images asked to go %q:\n%s", exists(dir), s.asked(), end)
	}
}

// A stop is heeded before each removal, of a copy and of an image: what was
// removed until then is said, the rest stays, and so does the update, which
// has succeeded.
func TestAStopEndsTheRemovalBeforeTheNextOne(t *testing.T) {
	for _, c := range []struct {
		name         string
		when         func(s *updateScenario, first string) bool
		copies       int
		images       int
		removedWords string
	}{
		{"once the first copy is gone", func(_ *updateScenario, first string) bool { return !exists(first) }, 1, 0, "Removed the copy an earlier update took (1 MiB)."},
		{"as the images are listed", func(s *updateScenario, _ string) bool { return s.hasCall("image ls ") }, 2, 0, "Removed the 2 copies earlier updates took (2 MiB)."},
		{"once the first image is gone", func(s *updateScenario, _ string) bool { return s.hasCall("image rm ") }, 2, 1, "Removed the 2 copies earlier updates took (2 MiB) and a CYFR image no longer needed (up to 512 MiB)."},
	} {
		t.Run(c.name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			first := s.copyAt("20260901T000000Z", "update", "ghcr.io/cyfrworks/cyfr:0.7.1", "ghcr.io/cyfrworks/cyfr:0.7.2")
			second := s.copyAt("20260902T000000Z", "update", "ghcr.io/cyfrworks/cyfr:0.7.1", "ghcr.io/cyfrworks/cyfr:0.7.2")
			s.answer("image-ls.out", imageID("b1")+" ghcr.io/cyfrworks/cyfr 0.7.1 <none>\n"+imageID("b2")+" ghcr.io/cyfrworks/cyfr 0.7.2 <none>\n")
			out, err := s.run(stoppedOnce{context.Background(), func() bool { return c.when(s, first) }})
			if err != nil {
				t.Fatalf("the update answered %v\n%s", err, out)
			}
			if exists(first) || exists(second) != (c.copies == 1) || len(s.asked()) != c.images {
				t.Errorf("the first copy is there: %v, the second: %v, the images asked to go: %q", exists(first), exists(second), s.asked())
			}
			if line := "\n" + c.removedWords + "\nIt was interrupted, so what it had still to remove stays.\n"; !strings.Contains(out, line) {
				t.Errorf("the update's end lacks %q:\n%s", line, out)
			}
		})
	}
}

// With storage in a bucket (S3) the copy holds none of its objects, and the
// way back says what going back undoes there.
func TestTheWayBackSaysWhatStaysInTheBucket(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), map[string]string{"CYFR_STORAGE": "s3"})
	want := "\nTo go back to release 0.8.0, restore the copy this update took, the one copy it keeps. That undoes what was done on this computer since, while newer objects stay in your bucket, and everyone signs in and enters their Vault's credentials again:\n"
	if end := s.updated(); !strings.Contains(end, want) {
		t.Errorf("the update ended on\n%s\nwant %q in it", end, want)
	}
}

// folderBytes counts what a copy's files hold, and follows no link out.
func TestFolderBytesCountsTheFilesAlone(t *testing.T) {
	dir := t.TempDir()
	big := filepath.Join(t.TempDir(), "big")
	for path, size := range map[string]int{filepath.Join(dir, "a"): 10, filepath.Join(dir, "b", "c"): 5, big: 1 << 20} {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, make([]byte, size), fs.FileMode(0o600)); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(big, filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	if n := folderBytes(dir); n != 15 {
		t.Errorf("the folder holds %d bytes, want 15", n)
	}
}
