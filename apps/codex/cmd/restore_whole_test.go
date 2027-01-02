// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"archive/tar"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
)

// stages are the copies of a snapshot that restores hold in CYFR's folder, or
// left there.
func (r *restoreScenario) stages() []string {
	r.t.Helper()
	found, err := filepath.Glob(filepath.Join(r.project, stagesFolder, stageNames+"*"))
	if err != nil {
		r.t.Fatal(err)
	}
	return found
}

// record changes the snapshot's record.
func (r *restoreScenario) record(change func(m map[string]any)) {
	r.t.Helper()
	at := filepath.Join(r.dir, "snapshot.json")
	var m map[string]any
	if err := json.Unmarshal([]byte(read(r.t, at)), &m); err != nil {
		r.t.Fatal(err)
	}
	change(m)
	data, err := json.Marshal(m)
	if err == nil {
		err = os.WriteFile(at, data, 0o600)
	}
	if err != nil {
		r.t.Fatal(err)
	}
}

// chmod gives the project's file rel the permissions mode, whatever the umask.
func (s *updateScenario) chmod(rel string, mode os.FileMode) {
	s.t.Helper()
	if err := os.Chmod(filepath.Join(s.project, rel), mode); err != nil {
		s.t.Fatal(err)
	}
}

// mode is the permissions of the project's file rel.
func (s *updateScenario) mode(rel string) os.FileMode {
	s.t.Helper()
	info, err := os.Stat(filepath.Join(s.project, rel))
	if err != nil {
		s.t.Fatal(err)
	}
	return info.Mode().Perm()
}

// liveElsewhere has the database held by a server of another machine, which
// refuses a restore once the files of CYFR's folder are the snapshot's.
func (r *restoreScenario) liveElsewhere() {
	r.answer("eval.out", `CYFR_LIVE_SLOTS={"release":"0.8.0","slots":[{"instance":"c1","node":"cyfr@other-host","owner":"o2","release":"0.8.0","lease_until":"2026-10-16T12:00:12Z"}]}`+"\n")
}

// emptyArchive is an archive of no entry, whole.
func emptyArchive(t *testing.T) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := tar.NewWriter(&b).Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

const (
	savedOverride = "services:\n  cyfrd:\n    labels:\n      cyfr.saved: '1'\n"
	sinceOverride = "services:\n  cyfrd:\n    labels:\n      cyfr.since: '1'\n"
)

// What a restore puts back is what it checked, whatever becomes of the snapshot
// once its person is asked: another archive of the folders programs keep in
// the place of the real one, a database cut short, other settings, or the disk it
// is on taken away.
func TestARestorePutsBackWhatItCheckedWhateverBecomesOfTheSnapshot(t *testing.T) {
	put := func(r *restoreScenario, part string, data []byte) {
		if err := os.WriteFile(filepath.Join(r.dir, filepath.FromSlash(part)), data, 0o600); err != nil {
			r.t.Fatal(err)
		}
	}
	for name, change := range map[string]func(r *restoreScenario){
		"an empty archive in the real one's place": func(r *restoreScenario) { put(r, "homes", emptyArchive(r.t)) },
		"an archive cut short":                     func(r *restoreScenario) { put(r, "homes", []byte("homes")) },
		"a database cut short":                     func(r *restoreScenario) { put(r, "home/home.db", nil) },
		"another .env.locus and override": func(r *restoreScenario) {
			put(r, locusEnvFile, []byte("LOCUS_X=changed\n"))
			put(r, "docker-compose.override.yml", []byte(sinceOverride))
		},
		"another compose file and record": func(r *restoreScenario) {
			put(r, composePart, []byte("services: {}\n"))
			put(r, "snapshot.json", []byte("{}"))
		},
		"all of it gone": func(r *restoreScenario) {
			if err := os.RemoveAll(r.dir); err != nil {
				r.t.Fatal(err)
			}
		},
	} {
		t.Run(name, func(t *testing.T) {
			var volume string
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				volume = s.addLocus()
				keptFile(t, volume, signIn, "token-of-the-program")
				s.edit(locusEnvFile, "LOCUS_X=saved\n")
				s.edit("docker-compose.override.yml", savedOverride)
			})
			compose := read(t, filepath.Join(r.dir, composePart))
			keptFile(t, volume, signIn, "since")
			r.edit(databaseAt, migratedDatabase)
			r.edit(locusEnvFile, "LOCUS_X=since\n")
			askedOf(t, true, &onRead{Reader: strings.NewReader(r.folderName() + "\n"), then: func() { change(r) }})
			out, err := r.restore(true)
			if err != nil {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			for at, want := range map[string]string{
				filepath.Join(volume, filepath.FromSlash(signIn)): "token-of-the-program",
				databaseAt: sqliteBytes, ".env": ofFolder(r.project, string(r.env)), composeName: compose,
				locusEnvFile: "LOCUS_X=saved\n", "docker-compose.override.yml": savedOverride,
			} {
				if got := read(t, at); got != want {
					t.Errorf("%s holds %q, want what the backup held when it was checked, %q", at, got, want)
				}
			}
			if left := r.stages(); len(left) != 0 {
				t.Errorf("the restore left its copy of the backup: %v", left)
			}
		})
	}
}

// While its person is asked a restore holds a copy of every key of CYFR: in a
// folder this account alone may enter, each file this account's alone. It is gone
// however the restore ends.
func TestTheCopyARestoreWorksFromIsPrivateAndGoesWithIt(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		s.edit("docker-compose.override.yml", savedOverride)
	})
	seen := 0
	look := func() {
		for _, folder := range r.stages() {
			filepath.WalkDir(folder, func(p string, d fs.DirEntry, err error) error {
				if err != nil {
					t.Error(err)
					return err
				}
				seen++
				if info, err := d.Info(); err != nil || runtime.GOOS != "windows" && d.Type()&fs.ModeSymlink == 0 && info.Mode().Perm()&0o077 != 0 {
					t.Errorf("another account may read %s (%v, %v)", p, info.Mode(), err)
				}
				return nil
			})
		}
	}
	for typed, ends := range map[string]string{"no\n": "Nothing was changed", r.folderName() + "\n": ""} {
		seen = 0
		askedOf(t, true, &onRead{Reader: strings.NewReader(typed), then: look})
		if out, err := r.restore(true); (err == nil) != (ends == "") || err != nil && !strings.Contains(err.Error(), ends) {
			t.Fatalf("%q typed: cyfr restore answered %v\n%s", typed, err, out)
		}
		if seen < len(snapshotParts) {
			t.Errorf("%q typed: the restore held %d files and folders of its own at the question", typed, seen)
		}
		if left := r.stages(); len(left) != 0 {
			t.Errorf("%q typed: the restore left its copy: %v", typed, left)
		}
	}
}

// A copy that a restore which was killed left goes with the next command that
// takes the stack's lock, and with the next restore before it asks. One that a
// restore still works from stays, and so does whatever else lies in .cyfr/, by a
// name like it or by the very name: nothing is made in it to find out.
func TestAKilledRestoresCopyGoesWithTheNextCommand(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	copied := func() *ownCopy {
		o := &ownCopy{}
		if _, err := o.take(t.Context(), r.dir, io.Discard); err != nil {
			t.Fatal(err)
		}
		return o
	}
	const id = "0123456789abcdef"
	theirs := map[string]string{
		"restore-notes/notes.txt":                  "mine",
		"restore-" + id + "/snapshot/.env":         "SECRET=1\n",
		"restore-" + id[1:] + "f/" + stageMark:     "",
		"restore-" + id[2:] + "ff/" + stageMark:    strings.Repeat("x", len(stageSays)),
		"restore-" + id + "0/" + stageMark:         stageSays,
		"restore-" + id[3:] + "fff":                "a file",
		"Restore-" + strings.ToUpper(id) + "/kept": "mine",
	}
	for name, content := range theirs {
		r.edit(filepath.Join(stagesFolder, name), content)
	}
	works := copied()
	defer works.drop(io.Discard)
	for command, run := range map[string]func(){
		"backup": func() {
			updateNow = func() time.Time { return takenAt.Add(time.Hour) }
			if out, err := r.backup(); err != nil {
				t.Fatalf("cyfr backup answered %v\n%s", err, out)
			}
		},
		"a restore that is not gone on with": func() {
			askedOf(t, true, strings.NewReader("no\n"))
			if out, err := r.restore(true); err == nil {
				t.Fatalf("cyfr restore went on:\n%s", out)
			}
		},
	} {
		left := copied()
		left.homes.Close()
		left.release()
		before := treeOf(t, filepath.Join(r.project, stagesFolder))
		for at := range before {
			if strings.HasPrefix(at, filepath.Join(r.project, left.folder)) {
				delete(before, at)
			}
		}
		run()
		if fileExists(left.folder) {
			t.Errorf("%s: the copy a killed restore left is there", command)
		}
		if after := treeOf(t, filepath.Join(r.project, stagesFolder)); !maps.Equal(before, after) {
			t.Errorf("%s: what is no killed restore's changed:\nbefore %v\nafter  %v", command, before, after)
		}
	}
}

// A snapshot the disk of CYFR's folder has not the room for a copy of is refused
// before anything stops, with what it takes and what to free.
func TestARestoreWithoutTheRoomForItsCopyStopsNothing(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("a file of this size with nothing in it is made on Linux alone")
	}
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	if err := os.Truncate(filepath.Join(r.dir, "homes"), 12<<40); err != nil {
		t.Skipf("the disk makes no such file: %v", err)
	}
	before := treeOf(t, filepath.Join(r.project, "data"))
	out, err := r.restore(true)
	if err == nil || !strings.Contains(err.Error(), "Nothing was changed. Free at least ") || !strings.Contains(err.Error(), "run `"+restoreCommand(r.dir)+"` again") {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	r.nothingStopped()
	if left := r.stages(); len(left) != 0 || !maps.Equal(before, treeOf(t, filepath.Join(r.project, "data"))) {
		t.Errorf("the refused restore changed something, or left %v", left)
	}
}

// An interrupt while the snapshot is copied ends the restore with nothing changed
// and nothing left.
func TestARestoreInterruptedAtItsCopyChangesNothing(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	var out bytes.Buffer
	err := runRestore(ctx, r.dir, true, &out, &out)
	wantInterrupted(t, err, errRestoreInterrupted.Error())
	r.nothingStopped()
	if left := r.stages(); len(left) != 0 {
		t.Errorf("it left its copy: %v", left)
	}
}

// A snapshot that does not say what its archive of the folders programs keep is
// held to is refused before anything stops, one without any entry in it, which
// is a whole archive, in the real one's place among them; so is one that does not
// say whose its files of CYFR's folder were to read.
func TestARestoreNeedsTheWholeRecord(t *testing.T) {
	for name, drop := range map[string][]string{
		"no size and no digest": {"homes_size", "homes_sha256"},
		"no size":               {"homes_size"},
		"no digest":             {"homes_sha256"},
		"no permissions":        {"modes"},
	} {
		t.Run(name, func(t *testing.T) {
			var volume string
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				volume = s.addLocus()
				keptFile(t, volume, signIn, "token-of-the-program")
			})
			keptFile(t, volume, signIn, "since")
			empty := emptyArchive(t)
			sum := sha256.Sum256(empty)
			if err := os.WriteFile(filepath.Join(r.dir, "homes"), empty, 0o600); err != nil {
				t.Fatal(err)
			}
			r.record(func(m map[string]any) {
				m["homes_size"], m["homes_sha256"] = len(empty), hex.EncodeToString(sum[:])
				for _, field := range drop {
					if _, there := m[field]; !there {
						t.Fatalf("the backup's record has no %s", field)
					}
					delete(m, field)
				}
			})
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), "snapshot.json does not record") || !strings.HasSuffix(err.Error(), "; nothing was changed") {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			r.nothingStopped()
			if got := read(t, filepath.Join(volume, filepath.FromSlash(signIn))); got != "since" {
				t.Errorf("the program's sign-in is %q", got)
			}
		})
	}
}

// A file of the snapshot that this account cannot read is met before anything
// stops, whichever it is.
func TestARestoreRefusesAFileItCannotReadBeforeTheStop(t *testing.T) {
	if runtime.GOOS == "windows" || os.Geteuid() == 0 {
		t.Skip("root reads every file, and Windows has no such permissions")
	}
	for _, part := range []string{caddyfile, locusEnvFile, "docker-compose.override.yml", composePart, "home/blobs/ab/x", "scaffold/" + aGuide} {
		t.Run(part, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				s.edit(caddyfile, "# saved\n")
				s.edit(locusEnvFile, "LOCUS_X=saved\n")
				s.edit("docker-compose.override.yml", savedOverride)
			})
			before := treeOf(t, r.project)
			if err := os.Chmod(filepath.Join(r.dir, filepath.FromSlash(part)), 0); err != nil {
				t.Fatal(err)
			}
			out, err := r.restore(true)
			if err := os.Chmod(filepath.Join(r.dir, filepath.FromSlash(part)), 0o600); err != nil {
				t.Fatal(err)
			}
			if err == nil || !strings.Contains(err.Error(), "permission denied") || !strings.HasSuffix(err.Error(), "; nothing was changed") {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			r.nothingStopped()
			if after := treeOf(t, r.project); !maps.Equal(before, after) {
				t.Errorf("the refused restore changed CYFR's folder:\nbefore %v\nafter  %v", before, after)
			}
		})
	}
}

// CYFR's folder holds a file that would configure what is put back and that the
// snapshot has none of: the restore says which before anything stops, and leaves it
// to its person, since it is theirs. Once it is gone the restore goes on, and the
// folder has the snapshot's files and no other.
func TestARestoreRefusesAFileTheSnapshotHasNot(t *testing.T) {
	for _, name := range ownerFiles {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				if name == caddyfile {
					s.lose(name)
				}
				if name == "compose.override.yml" {
					s.edit("docker-compose.override.yml", savedOverride)
				}
			})
			r.lose("docker-compose.override.yml")
			r.edit(name, "# since\n")
			out, err := r.restore(true)
			if err == nil || !strings.Contains(err.Error(), "CYFR's folder has "+name+" and the backup has none") || !strings.Contains(err.Error(), "Nothing was changed.") {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			r.nothingStopped()
			if got := read(t, name); got != "# since\n" {
				t.Errorf("the refused restore left %q of it", got)
			}
			r.lose(name)
			if out, err := r.restore(true); err != nil {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			for _, name := range ownerFiles {
				if held, has := fileExists(filepath.Join(r.dir, name)), fileExists(name); held != has {
					t.Errorf("the backup has %s: %t, and CYFR's folder: %t", name, held, has)
				}
			}
		})
	}
}

// Each name compose takes an override by is one the snapshot holds it by and the
// restore puts it back by.
func TestAnOverrideIsSavedByWhicheverNameItHas(t *testing.T) {
	for _, name := range access.ComposeOverrideFiles {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.edit(name, savedOverride) })
			r.lose(name)
			if out, err := r.restore(true); err != nil {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			if got := read(t, name); got != savedOverride {
				t.Errorf("%s holds %q", name, got)
			}
		})
	}
	t.Run("two of them", func(t *testing.T) {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.backupScaffold()
		s.edit("compose.override.yml", savedOverride)
		s.edit("docker-compose.override.yml", savedOverride)
		if out, err := s.backup(); err == nil || !strings.Contains(err.Error(), "of which docker compose reads one. Keep one") {
			t.Fatalf("cyfr backup answered %v\n%s", err, out)
		}
		s.nothingStopped()
		s.noBackups()
	})
}

// A restore that is refused once the snapshot's files are in place leaves every
// file of CYFR's folder as it was: its bytes, its permissions, a link as a link and
// what it leads to, one of any name the restore could have used for itself, and
// no folder that was not there. One refused before that touches none.
func TestARefusedRestoreLeavesTheFolderAsItWas(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("a link needs a privilege on Windows, which has no permissions")
	}
	for name, refuse := range map[string]func(r *restoreScenario){
		"a live server elsewhere": (*restoreScenario).liveElsewhere,
		"no bar for CYFR":         func(r *restoreScenario) { r.answer("config.nobar", "") },
		"a snapshot not whole":    func(r *restoreScenario) { r.record(func(m map[string]any) { m["complete"] = false }) },
	} {
		t.Run(name, func(t *testing.T) {
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				s.edit(caddyfile, "# saved\n")
				s.edit("docker-compose.override.yml", savedOverride)
			})
			theirs := filepath.Join(t.TempDir(), "override.yml")
			if err := os.WriteFile(theirs, []byte(sinceOverride), 0o640); err != nil {
				t.Fatal(err)
			}
			r.lose("docker-compose.override.yml")
			if err := os.Symlink(theirs, "docker-compose.override.yml"); err != nil {
				t.Fatal(err)
			}
			r.edit(caddyfile, "# since\n")
			r.chmod(caddyfile, 0o604)
			r.chmod(".env", 0o640)
			r.chmod(composeName, 0o600)
			if err := os.RemoveAll("wit"); err != nil {
				t.Fatal(err)
			}
			for _, own := range []string{".docker-compose.yml.restore", ".docker-compose.override.yml.restore"} {
				r.edit(own, "the person's own\n")
			}
			refuse(r)
			before, outside := treeOf(t, r.project), treeOf(t, filepath.Dir(theirs))
			out, err := r.restore(true)
			if err == nil {
				t.Fatalf("cyfr restore was not refused:\n%s", out)
			}
			if after := treeOf(t, r.project); !maps.Equal(before, after) {
				for at := range after {
					if before[at] != after[at] {
						t.Errorf("%s was %q and is %q", at, before[at], after[at])
					}
				}
				for at := range before {
					if _, there := after[at]; !there {
						t.Errorf("%s is gone", at)
					}
				}
			}
			if to, err := os.Readlink("docker-compose.override.yml"); err != nil || to != theirs || !maps.Equal(outside, treeOf(t, filepath.Dir(theirs))) {
				t.Errorf("the link leads to %q (%v), and what is there: %v", to, err, treeOf(t, filepath.Dir(theirs)))
			}
		})
	}
}

// A configuration file that is a link to where the person keeps it is saved by
// what it leads to, and restored there: the link stays one. One that leads
// nowhere, or to no file, is refused before anything stops, by both.
func TestALinkedFileIsSavedAndRestoredThroughItsLink(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("a link needs a privilege on Windows")
	}
	names := []string{caddyfile, locusEnvFile, "docker-compose.override.yml", composeName}
	kept := t.TempDir()
	link := func(s *updateScenario, name string) string {
		at := filepath.Join(kept, name)
		if data, err := os.ReadFile(filepath.Join(s.project, name)); err == nil {
			if err := os.WriteFile(at, data, 0o640); err != nil {
				t.Fatal(err)
			}
			s.lose(name)
		} else if err := os.WriteFile(at, []byte("# saved "+name+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(at, filepath.Join(s.project, name)); err != nil {
			t.Fatal(err)
		}
		return at
	}
	saved := map[string]string{}
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		for _, name := range names {
			saved[name] = read(t, link(s, name))
		}
	})
	for _, name := range names {
		if err := os.WriteFile(filepath.Join(kept, name), []byte("# since\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if out, err := r.restore(true); err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	for _, name := range names {
		if to, err := os.Readlink(name); err != nil || to != filepath.Join(kept, name) || read(t, to) != saved[name] {
			t.Errorf("%s leads to %q (%v), which holds %q", name, to, err, read(t, name))
		}
	}
	for _, name := range names[:3] {
		for to, says := range map[string]string{filepath.Join(kept, "gone"): "is a link to a file that is not there", kept: "is not a file"} {
			r.lose(name)
			if err := os.Symlink(to, name); err != nil {
				t.Fatal(err)
			}
			for command, run := range map[string]func() (string, error){"backup": r.backup, "restore": func() (string, error) { return r.restore(true) }} {
				os.Remove(filepath.Join(r.fake, "log"))
				if out, err := run(); err == nil || !strings.Contains(err.Error(), name+" "+says) || !strings.Contains(err.Error(), "nothing was changed") {
					t.Errorf("cyfr %s with %s linked to %s answered %v\n%s", command, name, to, err, out)
				}
				r.nothingStopped()
			}
		}
		r.lose(name)
		link(r.updateScenario, name)
	}
}

// Whose a file of CYFR's folder was to read comes back with it, whatever it was
// there: a private one over one that everybody reads is private, from the first
// byte of it.
func TestARestoreGivesEachFileThePermissionsItHad(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Windows has no such permissions")
	}
	saved := map[string]os.FileMode{caddyfile: 0o600, locusEnvFile: 0o640, "docker-compose.override.yml": 0o600, composeName: 0o604}
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		for name, mode := range saved {
			if name != composeName {
				s.edit(name, "# private\n")
			}
			s.chmod(name, mode)
		}
	})
	for name := range saved {
		if info, err := os.Stat(filepath.Join(r.dir, map[bool]string{true: composePart, false: name}[name == composeName])); err != nil || info.Mode().Perm() != 0o600 {
			t.Errorf("the backup's %s is %v (%v), want 0600", name, info, err)
		}
		r.edit(name, "# since\n")
		r.chmod(name, 0o666)
	}
	if out, err := r.restore(true); err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	for name, mode := range saved {
		if got := r.mode(name); got != mode {
			t.Errorf("%s is %o after the restore, want %o as it was saved", name, got, mode)
		}
	}
}

// The names in the folders programs keep are Linux's: one with a backslash in it
// is one like another, and is saved and restored.
func TestAKeptFileMayHaveAnyNameLinuxHas(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Windows makes no such file")
	}
	const odd = keptHome + `0a1b/programs/mcp_1/C:\Users\me "notes"`
	var volume string
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		volume = s.addLocus()
		keptFile(t, volume, odd, "saved")
	})
	keptFile(t, volume, odd, "since")
	if out, err := r.restore(true); err != nil {
		t.Fatalf("cyfr restore answered %v\n%s", err, out)
	}
	if got := read(t, filepath.Join(volume, odd)); got != "saved" {
		t.Errorf("it holds %q", got)
	}
}

// An archive that tar would stop in the middle of, once the folders were cleared,
// is refused before anything stops. Its refusal says what is wrong and names
// nothing in anybody's folder: the name is in the log beside the snapshot, this
// account's alone.
func TestAnArchiveNoRestoreWritesIsRefusedWithoutANameInIt(t *testing.T) {
	const secret = "letters-to-a-lawyer"
	dir := func(name string) *tar.Header { return &tar.Header{Name: name, Typeflag: tar.TypeDir, Mode: 0o700} }
	file := func(name string) *tar.Header { return &tar.Header{Name: name, Typeflag: tar.TypeReg, Mode: 0o600} }
	for name, c := range map[string]struct {
		entries []*tar.Header
		says    string
	}{
		"outside":            {[]*tar.Header{file("./a/../../" + secret)}, "holds an entry outside of them"},
		"from the root":      {[]*tar.Header{file("/" + secret)}, "holds an entry outside of them"},
		"through a link":     {[]*tar.Header{{Name: "./" + secret, Typeflag: tar.TypeSymlink, Linkname: "/etc"}, file("./" + secret + "/x")}, "holds an entry in what is no folder"},
		"in a file":          {[]*tar.Header{file("./" + secret), file("./" + secret + "/x")}, "holds an entry in what is no folder"},
		"a name of no file":  {[]*tar.Header{dir("./a/"), {Name: "./a/" + secret, Typeflag: tar.TypeLink, Linkname: "./a/gone"}}, "holds a second name of a file that is not in it"},
		"a name of a folder": {[]*tar.Header{dir("./a/"), {Name: "./" + secret, Typeflag: tar.TypeLink, Linkname: "./a"}}, "holds a second name of a file that is not in it"},
		// tar looks for it at ./f, and not where the name leads.
		"a name by a way back":   {[]*tar.Header{dir("./a/"), file("./a/f"), {Name: "./a/" + secret, Typeflag: tar.TypeLink, Linkname: "./a/b/../f"}}, "holds a second name of a file that is not in it"},
		"a name of a long way":   {[]*tar.Header{file("./f"), {Name: "./" + secret, Typeflag: tar.TypeLink, Linkname: strings.Repeat("./", keptNameMax/2) + "./f"}}, "holds a path too long to be written back"},
		"a device":               {[]*tar.Header{{Name: "./" + secret, Typeflag: tar.TypeChar, Devmajor: 1, Devminor: 3}}, "holds a device, or a kind of entry no restore writes"},
		"a name longer than any": {[]*tar.Header{file("./" + secret + "/" + strings.Repeat("n/", keptNameMax/2) + "n")}, "holds a path too long to be written back"},
	} {
		t.Run(name, func(t *testing.T) {
			var volume string
			r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
				volume = s.addLocus()
				keptFile(t, volume, signIn, "token-of-the-program")
			})
			r.archive(c.entries...)
			out, err := r.restore(true)
			logged := filepath.Join(filepath.Dir(r.dir), "restore-"+filepath.Base(r.dir)+".log")
			if err == nil || !strings.Contains(err.Error(), "its archive of the programs' folders "+c.says) || !strings.Contains(err.Error(), "nothing was changed") || !strings.Contains(err.Error(), logged) {
				t.Fatalf("cyfr restore answered %v\n%s", err, out)
			}
			if strings.Contains(out+err.Error(), secret) {
				t.Errorf("it says a name in a person's folder:\n%v\n%s", err, out)
			}
			if !strings.Contains(read(t, logged), secret) {
				t.Errorf("%s does not say which entry: %q", logged, read(t, logged))
			}
			if info, err := os.Stat(logged); err != nil || runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
				t.Errorf("%s is %v (%v), want 0600", logged, info, err)
			}
			r.nothingStopped()
			if got := read(t, filepath.Join(volume, filepath.FromSlash(signIn))); got != "token-of-the-program" {
				t.Errorf("the program's sign-in is %q", got)
			}
		})
	}
}

// archive gives the snapshot an archive of the folders programs keep that holds
// entries, and has its record say so.
func (r *restoreScenario) archive(entries ...*tar.Header) {
	r.t.Helper()
	var b bytes.Buffer
	tw := tar.NewWriter(&b)
	for _, h := range entries {
		if err := tw.WriteHeader(h); err != nil {
			r.t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		r.t.Fatal(err)
	}
	sum := sha256.Sum256(b.Bytes())
	if err := os.WriteFile(filepath.Join(r.dir, "homes"), b.Bytes(), 0o600); err != nil {
		r.t.Fatal(err)
	}
	r.record(func(m map[string]any) { m["homes_size"], m["homes_sha256"] = b.Len(), hex.EncodeToString(sum[:]) })
}

// What a program may leave in its folder is no reason to refuse it: links to
// anywhere, a second name of a file or of a link, a fifo, a file with holes, and
// the mark an overlay leaves of a name that is gone.
func TestAnArchiveOfWhatProgramsKeepIsWhole(t *testing.T) {
	var b bytes.Buffer
	tw := tar.NewWriter(&b)
	for _, h := range []*tar.Header{
		{Name: "./", Typeflag: tar.TypeDir}, {Name: "./a/", Typeflag: tar.TypeDir},
		{Name: "./a/f", Typeflag: tar.TypeReg, Size: 3000}, {Name: "./a/second", Typeflag: tar.TypeLink, Linkname: "./a/f"},
		{Name: "./a/out", Typeflag: tar.TypeSymlink, Linkname: "../../../etc/passwd"}, {Name: "./a/out2", Typeflag: tar.TypeLink, Linkname: "./a/out"},
		{Name: "./a/..b", Typeflag: tar.TypeReg}, {Name: "./a/fifo", Typeflag: tar.TypeFifo}, {Name: "./a/gone", Typeflag: tar.TypeChar},
	} {
		err := tw.WriteHeader(h)
		if err == nil && h.Size > 0 {
			_, err = tw.Write(make([]byte, h.Size))
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(b.Bytes())
	digest := hex.EncodeToString(sum[:])
	if err := checkHomes(bytes.NewReader(b.Bytes()), int64(b.Len()), digest); err != nil {
		t.Errorf("it is refused: %v", err)
	}
	// Cut anywhere, its last file ending in zeros among it, it is not whole.
	for _, n := range []int{b.Len() - 512, b.Len() - 1024, b.Len() - 1025, 512, 0} {
		cut := b.Bytes()[:n]
		sum := sha256.Sum256(cut)
		if err := checkHomes(bytes.NewReader(cut), int64(n), hex.EncodeToString(sum[:])); err == nil {
			t.Errorf("its first %d bytes of %d are taken for whole", n, b.Len())
		}
	}
	unread := errors.New("the disk answers no more")
	if err := checkHomes(io.MultiReader(bytes.NewReader(b.Bytes()[:4096]), errReader{unread}), int64(b.Len()), digest); err == nil || !strings.Contains(err.Error(), unread.Error()) {
		t.Errorf("a disk that fails is answered with %v", err)
	}
}

type errReader struct{ err error }

func (e errReader) Read([]byte) (int, error) { return 0, e.err }

// The record names the permissions of exactly the files it lists.
func TestTheRecordOfPermissionsIsHeldToTheFiles(t *testing.T) {
	for name, modes := range map[string]map[string]string{
		"none of a file it lists":    {composePart: "0644"},
		"one of a file it lists not": {composePart: "0644", caddyfile: "0644", locusEnvFile: "0600"},
		"one of no file":             {composePart: "0644", caddyfile: "0644", ".env": "0644"},
		"no permissions":             {composePart: "0644", caddyfile: "644"},
		"more than permissions":      {composePart: "0644", caddyfile: "4755"},
	} {
		s := &snapshotFiles{parts: map[string]bool{composePart: true, caddyfile: true}, manifest: snapshotManifest{Modes: modes}}
		if err := checkModes(s); err == nil {
			t.Errorf("%s: %v is taken", name, slices.Sorted(maps.Keys(modes)))
		}
	}
}
