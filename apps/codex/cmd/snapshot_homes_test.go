// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// addLocus gives the scenario's `compose config` answer the Locus service
// as the shipped file declares it, on an image built from the tree as the
// Compose proof's runtime case runs it (the service is known by its
// kept-homes mount, not its image): its kept-homes mount the homes
// volume, named after the project; and answers that volume's folder in
// the fake docker, where a run through the stack mounts it.
func (s *updateScenario) addLocus() string {
	s.t.Helper()
	raw, err := os.ReadFile(filepath.Join(s.fake, "config.out"))
	if err != nil {
		s.t.Fatal(err)
	}
	var config map[string]any
	if err := json.Unmarshal(raw, &config); err != nil {
		s.t.Fatal(err)
	}
	name := access.ProjectName(s.project) + "_homes"
	config["services"].(map[string]any)["locus"] = map[string]any{
		"image":   "cyfr-locus:built-from-the-tree",
		"volumes": []map[string]any{{"type": "volume", "source": "homes", "target": keptRoot, "volume": map[string]any{}}},
	}
	config["volumes"] = map[string]any{"homes": map[string]any{"name": name}}
	if raw, err = json.Marshal(config); err != nil {
		s.t.Fatal(err)
	}
	s.answer("config.out", string(raw))
	volume := filepath.Join(s.fake, "volumes", name)
	if err := os.MkdirAll(volume, 0o755); err != nil {
		s.t.Fatal(err)
	}
	return volume
}

// keptFile writes a file of a person's folder on the kept-homes volume.
func keptFile(t *testing.T, volume, rel, content string) {
	t.Helper()
	p := filepath.Join(volume, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
}

// signIn is a program's sign-in in its person's kept folder, as the
// keeper lays a folder disk out (apps/locus/keeper/internal/home/disk.go).
const signIn = "0a1b/programs/mcp_1/.config/sign-in"

// A restore brings the folders programs keep back as the snapshot took
// them: the update's snapshot holds them (its part homes), and after the
// volume changed, the restore empties it and writes them back, so a
// program's sign-in is there again, its bytes and mode, and what was
// written since is gone. Both writes mount the kept-homes volume alone,
// writable, and hold the four capabilities the extraction needs.
func TestARestoreBringsBackTheFoldersProgramsKeep(t *testing.T) {
	var volume string
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		volume = s.addLocus()
		keptFile(t, volume, signIn, "token-of-the-program")
		keptFile(t, volume, ".disks/0a1b.json", `{"athanor":"a","form":"directory","uid":40001,"homes":["mcp_1"]}`)
	})
	snap, err := readSnapshot(r.dir)
	if err != nil {
		t.Fatal(err)
	}
	if !snap.parts["homes"] {
		t.Fatalf("the update's snapshot holds no folders programs keep: %v", snap.manifest.Parts)
	}
	if err := os.RemoveAll(filepath.Join(volume, "0a1b")); err != nil {
		t.Fatal(err)
	}
	keptFile(t, volume, "since/written", "after the snapshot")

	if out, err := r.restore(false); err != nil {
		t.Fatalf("restore: %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(volume, filepath.FromSlash(signIn))); got != "token-of-the-program" {
		t.Errorf("the program's sign-in reads %q after the restore", got)
	}
	if info, err := os.Stat(filepath.Join(volume, filepath.FromSlash(signIn))); err != nil || info.Mode().Perm() != 0o600 {
		t.Errorf("the program's sign-in is %v (%v), want mode 0600", info, err)
	}
	if got := read(t, filepath.Join(volume, ".disks", "0a1b.json")); !strings.Contains(got, `"uid":40001`) {
		t.Errorf("the keeper's record reads %q after the restore", got)
	}
	if _, err := os.Lstat(filepath.Join(volume, "since")); !os.IsNotExist(err) {
		t.Errorf("what was written since the snapshot is still there (%v)", err)
	}
	head := "run --ulimit core=1:1 --rm --name NAME --label cyfr.restore-write=" + access.ProjectName(r.project) +
		" --pull never --network none --log-driver none --user 0:0 --cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add FSETID --security-opt no-new-privileges --read-only"
	mount := " --mount type=volume,source=" + access.ProjectName(r.project) + "_homes,target=" + keptRoot + " " + stackImage
	want := []string{
		head + " --entrypoint find" + mount + " " + keptRoot + " -mindepth 1 -delete",
		head + " -i --entrypoint tar" + mount + " -x -f - -C " + keptRoot + " --numeric-owner --same-owner --same-permissions",
	}
	if got := slices.DeleteFunc(r.stackWrites(), func(l string) bool { return !strings.Contains(l, "target="+keptRoot) }); !slices.Equal(got, want) {
		t.Errorf("the folders programs keep were written with\n%s\nwant\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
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

// A backup whose snapshot the disk that holds backups/ has not the room
// for is refused before anything stops, saying what it needs and what is
// free.
func TestABackupWithoutTheRoomStopsNothing(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	volume := s.addLocus()
	keptFile(t, volume, signIn, "token-of-the-program")
	s.answer("du.out", "4611686018427387904\t/app/data\n4611686018427387904\ttotal\n")
	out, err := s.backup()
	if err == nil || !strings.HasPrefix(err.Error(), "The snapshot needs about ") ||
		!strings.Contains(err.Error(), "and the disk that holds backups/ has ") ||
		!strings.Contains(err.Error(), "free; nothing was stopped or changed. Free at least ") ||
		!strings.Contains(err.Error(), "there and run 'cyfr backup' again") {
		t.Fatalf("cyfr backup answered %v\n%s", err, out)
	}
	if !strings.Contains(err.Error(), "(the folders programs keep 4294967296.0 GiB, the storage root 4294967296.0 GiB)") {
		t.Errorf("the refusal does not say what each part needs: %v", err)
	}
	s.nothingStopped()
	s.noBackups()
}
