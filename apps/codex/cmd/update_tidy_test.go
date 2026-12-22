// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"encoding/json"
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

// copyAt puts a copy of 600 KiB into backups/name whose record says takenBy
// took it, or, for "", says nothing of it, as a cyfr before 0.6.0-alpha.24
// wrote it.
func (s *updateScenario) copyAt(name, takenBy string) string {
	s.t.Helper()
	at, err := time.Parse(snapshotFolder, name)
	if err != nil {
		s.t.Fatal(err)
	}
	record := map[string]any{"version": "0.7.0", "taken_at": at.Format(time.RFC3339), "parts": []string{"database", "storage"},
		"storage_adapter": "local", "scaffold": []string{}, "complete": true}
	if takenBy != "" {
		record["taken_by"] = takenBy
	}
	data, err := json.Marshal(record)
	if err != nil {
		s.t.Fatal(err)
	}
	s.edit(filepath.Join("backups", name, "database"), strings.Repeat("d", 300<<10))
	s.edit(filepath.Join("backups", name, "storage", "blobs", "x"), strings.Repeat("x", 300<<10))
	s.edit(filepath.Join("backups", name, "snapshot.json"), string(data))
	return filepath.Join(s.project, "backups", name)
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
		backups + " holds 2 older copies (2 MiB) that may be yours, so they stay. Remove the ones you do not need.\n" +
		"Where the CYFR app on another computer is behind, press Update app at its lower left.\n" +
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
	s.edit("backups/mine/snapshot.json", `{"taken_by":"update","mine":true}`)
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
		backups + " holds an older copy (1 MiB) that may be yours, so it stays. Remove it if you do not need it.\n" +
		"Where the CYFR app on another computer is behind, press Update app at its lower left.\n" +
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
		"\n" + backups + " holds 2 older copies (2 MiB) that may be yours, so they stay. Remove the ones you do not need.\n",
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

// A copy that cannot be removed fails nothing: the update ends well, says
// which and why, and removes the others. What is left of it is never
// restored, and the next update removes it.
func TestACopyThatCannotBeRemovedFailsNothing(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root removes from a folder nobody may write")
	}
	s := newUpdateScenario(t, shippedCompose(t), nil)
	stuck, other := s.copyAt("20260901T000000Z", "update"), s.copyAt("20260902T000000Z", "update")
	held := filepath.Join(stuck, "storage", "blobs")
	if err := os.Chmod(held, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(held, 0o700) })
	end := s.updated()
	for _, line := range []string{
		"\nRemoved the copy an earlier update took (1 MiB).\n",
		"\nThe copy " + stuck + ", which an earlier update took, could not be removed (unlinkat " + filepath.Join(held, "x") + ": permission denied).\n",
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
	if end := s.updated(); !strings.Contains(end, "\nRemoved the 2 copies earlier updates took (") || exists(stuck) {
		t.Errorf("the next update left %v:\n%s", s.in(), end)
	}
}

// Of the images on this machine an update removes CYFR's own alone, told by
// the repositories CYFR publishes to, and of those keeps the ones the
// running stack names and the ones its copy needs to go back, each by id
// and never by force: one Docker keeps, for a container or another name,
// stays, and one it cannot remove is said and fails nothing.
func TestAnUpdateRemovesOnlyCYFRsImagesNothingNeeds(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.updated()
	s.nextRelease()
	id := func(c string) string { return "sha256:" + strings.Repeat(c, 64) }
	s.answer("image-ls.out", strings.Join([]string{
		// The release that runs, by its digest, and by its id alone.
		id("a1") + " ghcr.io/cyfrworks/cyfr <none> " + digestNextCyfr,
		digestNextLocus + " ghcr.io/cyfrworks/cyfr-locus <none> <none>",
		// The one the copy goes back to, one of them under two tags.
		id("a2") + " ghcr.io/cyfrworks/cyfr 0.9.0 " + digestCyfr,
		id("a2") + " ghcr.io/cyfrworks/cyfr mine <none>",
		id("a3") + " ghcr.io/cyfrworks/cyfr-locus <none> " + digestLocus,
		// CYFR's of an older release.
		id("b1") + " ghcr.io/cyfrworks/cyfr 0.8.0 " + digestOlder,
		id("b2") + " ghcr.io/cyfrworks/cyfr-locus <none> " + digestOlder,
		id("b3") + " ghcr.io/cyfrworks/cyfr-enterprise <none> " + digestOlder,
		id("b4") + " ghcr.io/cyfrworks/cyfr <none> " + digestOldest,
		id("b5") + " ghcr.io/cyfrworks/cyfr-locus <none> " + digestOldest,
		id("b6") + " ghcr.io/cyfrworks/cyfr 0.7.0 " + digestOldest,
		id("b6") + " registry.example.com/mine 1 <none>",
		// Not CYFR's.
		id("c1") + " caddy 2.10-alpine " + digestOlder,
		id("c2") + " tailscale/tailscale v1.80 " + digestOlder,
		id("c3") + " ghcr.io/cyfrworks/cyfr-other 0.8.0 " + digestOlder,
		id("c4") + " cyfr 0.8.0 " + digestOlder,
		id("c5") + " registry.example.com/cyfrworks/cyfr 0.8.0 " + digestOlder,
		id("c6") + " <none> <none> <none>",
	}, "\n")+"\n")
	s.answer("image-rm-"+id("b4")+".err", "Error response from daemon: conflict: unable to delete b4b4b4b4b4b4 (cannot be forced) - image is being used by running container 0ce0c0ff4d64\n")
	s.answer("image-rm-"+id("b6")+".err", "Error response from daemon: conflict: unable to delete b6b6b6b6b6b6 (must be forced) - image is referenced in multiple repositories\n")
	s.answer("image-rm-"+id("b5")+".err", "Error response from daemon: open /var/lib/docker/tmp: no space left on device\n")
	end := s.updated()

	var removed []string
	for _, call := range s.dockerLog() {
		if strings.HasPrefix(call, "image rm ") {
			removed = append(removed, strings.TrimPrefix(call, "image rm "))
		}
	}
	if want := []string{id("b1"), id("b2"), id("b3"), id("b4"), id("b5"), id("b6")}; !slices.Equal(removed, want) {
		t.Errorf("the update removed %q, want %q", removed, want)
	}
	for _, line := range []string{
		"\nRemoved the copy an earlier update took (1 MiB) and 3 CYFR images no longer needed (up to 1.5 GiB).\n",
		"\nCYFR's image " + id("b5") + ", of another release, could not be removed (docker image rm exited 1: Error response from daemon: open /var/lib/docker/tmp: no space left on device).\n",
	} {
		if !strings.Contains(end, line) {
			t.Errorf("the update's end lacks %q:\n%s", line, end)
		}
	}
	if strings.Contains(end, id("b4")) || strings.Contains(end, id("b6")) {
		t.Errorf("the update names an image a container uses or another name holds:\n%s", end)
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
