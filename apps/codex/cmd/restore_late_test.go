// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"

	"github.com/cyfr/codex/internal/access"
)

// savedDuring has somebody save the file name of CYFR's folder, with lateEdit in
// it, once while docker answers the restore's call at: the line of the scenario's
// docker the call comes by.
func (r *restoreScenario) savedDuring(at, name string) { r.savedDuringCall(at, "", name) }

// savedDuringCall is savedDuring for a call there that has the words says.
func (r *restoreScenario) savedDuringCall(at, says, name string) {
	r.t.Helper()
	docker := strings.Replace(restoreFakeDocker, at, at+`      if [ -f "$d/late" ] && [[ "$*" = *"`+says+`"* ]]; then rm -f "`+name+`"; mv "$d/late" "`+name+`"; fi`+"\n", 1)
	if docker == restoreFakeDocker {
		r.t.Fatalf("the scenario's docker has no line %q", at)
	}
	r.answer("late", lateEdit)
	if err := os.WriteFile(filepath.Join(r.fake, "docker"), []byte(docker), 0o755); err != nil {
		r.t.Fatal(err)
	}
}

const (
	lateEdit = "# somebody's own, saved while the restore worked\n"
	// The restore lists networks once it has looked at the files and has changed
	// none, and asks who holds the database once it has changed them all.
	beforeAnyChange  = "  network)\n"
	afterEveryChange = "    run)\n"
)

// lateScenario is a snapshot of a CYFR with every file a restore changes, each of
// which has been changed since; and those files. Where laid, it had no Caddyfile and
// the update put one there.
func lateScenario(t *testing.T, laid bool) (*restoreScenario, []string) {
	files := []string{".env", composeName, "docker-compose.override.yml", locusEnvFile, caddyfile, "keeper.seccomp.json", filepath.FromSlash(aGuide), "roots.pem"}
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) {
		s.writeRoots("roots.pem", theirRoots())
		s.edit("docker-compose.override.yml", savedOverride)
		s.edit(locusEnvFile, "LOCUS_X=saved\n")
		if laid {
			s.lose(caddyfile)
		}
	})
	for _, name := range files {
		if name != caddyfile || !laid {
			r.edit(name, read(t, name)+"\n# since\n")
		}
	}
	return r, files
}

// What somebody saves into a file while a restore works is lost to none of it. A
// file they saved before the restore came to it is not changed and the restore
// refused, and one they saved after stays as they left it as the restore goes back.
// Every other file is what it was before.
func TestARestoreThatGoesBackLeavesWhatSomebodySavedMeanwhile(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the scenario's docker is a shell script")
	}
	for when, at := range map[string]string{"before": beforeAnyChange, "after": afterEveryChange} {
		for _, laid := range []bool{false, true} {
			_, files := lateScenario(t, laid)
			if laid {
				files = []string{caddyfile}
			}
			for _, name := range files {
				t.Run(when+map[bool]string{true: " laid", false: ""}[laid]+" "+filepath.ToSlash(name), func(t *testing.T) {
					r, _ := lateScenario(t, laid)
					before := treeOf(t, r.project)
					r.savedDuring(at, name)
					if when == "after" {
						r.liveElsewhere()
					}
					out, err := r.restore(true)
					if err == nil {
						t.Fatalf("cyfr restore was not refused\n%s", out)
					}
					if got := read(t, name); got != lateEdit {
						t.Errorf("of what somebody saved in %s is left\n%q\ncyfr restore answered %v", name, got, err)
					}
					says := name + " was changed a moment ago by someone else, and stays as it is"
					if when == "after" {
						says = "every file it had changed in CYFR's folder is as it was, except for " + name + ", which someone changed since and which stays so"
					}
					if !strings.Contains(err.Error(), says) {
						t.Errorf("cyfr restore answered\n%v\nand does not say\n%s", err, says)
					}
					if snapshot, barred := restoreBarred(".env"); barred {
						t.Errorf("nothing of CYFR's was changed, and the restore of %s bars it", snapshot)
					}
					after := treeOf(t, r.project)
					delete(before, filepath.Join(r.project, name))
					delete(after, filepath.Join(r.project, name))
					if !maps.Equal(before, after) {
						for _, at := range slices.Sorted(maps.Keys(after)) {
							if before[at] != after[at] {
								t.Errorf("%s was %q and is %q", at, before[at], after[at])
							}
						}
						t.Errorf("another file than %s is not as it was", name)
					}
				})
			}
		}
	}
}

// Certificates put back before the stop, and changed by somebody since, stay as
// they left them where the restore is refused.
func TestCertificatesSomebodyChangedAreNotTakenAway(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, func(s *updateScenario) { s.writeRoots("roots.pem", theirRoots()) })
	for name, change := range map[string]func(){
		"their bytes": func() { r.edit("roots.pem", sinceRoots()) },
		"their permissions": func() {
			if runtime.GOOS != "windows" {
				r.chmod("roots.pem", 0o640)
			}
		},
	} {
		r.lose("roots.pem")
		var left string
		r.engine.resuming = func() { change(); left = treeOf(t, r.project)[filepath.Join(r.project, "roots.pem")] }
		r.engine.resumeErr = errors.New("the journal does not read")
		out, err := r.restore(true)
		if err == nil || !strings.Contains(out, "which were not there before, are left as they are: somebody changed them since.") {
			t.Errorf("%s: cyfr restore answered %v\n%s", name, err, out)
		}
		if got := treeOf(t, r.project)[filepath.Join(r.project, "roots.pem")]; got != left || got == "" {
			t.Errorf("%s: they were left %q and are %q", name, left, got)
		}
	}
}

// A change is undone also where it was made and what came after it failed; and one
// that cannot be undone keeps no other from it.
func TestAChangeIsNotedOnceItIsMade(t *testing.T) {
	t.Chdir(t.TempDir())
	r := &restorer{updater: updater{engine: &fakeEngine{s: &fakeStack{t: t}, dir: "."}}, snap: &snapshotFiles{}, held: map[string]folderFile{}}
	hold := func(name string) folderFile {
		t.Helper()
		f, err := folderFile{name: name, linked: true}.read()
		if err != nil {
			t.Fatal(err)
		}
		r.held[name] = f
		return f
	}
	if err := os.WriteFile(caddyfile, []byte("before"), 0o600); err != nil {
		t.Fatal(err)
	}
	hold(caddyfile)
	t.Cleanup(func() { syncDir = access.SyncDir })
	syncDir = func(dir string) error { return &fs.PathError{Op: "sync", Path: dir, Err: syscall.EIO} }
	if err := r.change(folderFile{name: caddyfile, gone: true, linked: true}); !errors.Is(err, syscall.EIO) || fileExists(caddyfile) || len(r.changes) != 1 {
		t.Fatalf("the removal answered %v, with the file there: %t, and %d changes noted", err, fileExists(caddyfile), len(r.changes))
	}
	syncDir = access.SyncDir
	if theirs, err := r.undoChanges(); err != nil || len(theirs) > 0 || read(t, caddyfile) != "before" {
		t.Errorf("going back answered %v, %v, and left %q", theirs, err, read(t, caddyfile))
	}

	// One that was refused is none.
	r.changes = nil
	held := hold(caddyfile)
	if err := os.WriteFile(caddyfile, []byte("late"), 0o600); err != nil {
		t.Fatal(err)
	}
	r.held[caddyfile] = held
	if err := r.change(folderFile{name: caddyfile, data: []byte("the snapshot's"), mode: 0o600, linked: true}); err == nil || len(r.changes) != 0 || read(t, caddyfile) != "late" {
		t.Errorf("it answered %v, noted %d changes and left %q", err, len(r.changes), read(t, caddyfile))
	}

	// Nor is one refused last thing before it.
	hold(caddyfile)
	if err := r.change(folderFile{name: caddyfile, gone: true, only: func() bool { return false }}); err == nil || len(r.changes) != 0 || read(t, caddyfile) != "late" {
		t.Errorf("it answered %v, noted %d changes and left %q", err, len(r.changes), read(t, caddyfile))
	}

	// One that cannot be undone keeps no other from it.
	if err := os.WriteFile(".env", []byte("A=1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	hold(".env")
	if err := r.change(folderFile{name: ".env", data: []byte("A=2\n"), mode: 0o600, linked: true}); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir("folder", 0o700); err != nil {
		t.Fatal(err)
	}
	r.changes = append(r.changes, &fileChange{before: folderFile{name: "folder", gone: true, linked: true}, left: held})
	if _, err := r.undoChanges(); err == nil || !strings.Contains(err.Error(), "folder is not a file") || read(t, caddyfile) != "late" || read(t, ".env") != "A=1\n" {
		t.Errorf("going back answered %v, and left %q and in .env %q", err, read(t, caddyfile), read(t, ".env"))
	}
}

// What somebody makes of a file while the disk is waited for, after the restore put
// it there, is theirs: its bytes, and its permissions alone too.
func TestAFileChangedWhileTheDiskIsWaitedForIsTheirs(t *testing.T) {
	for name, change := range map[string]func() error{
		"its bytes": func() error { return os.WriteFile("roots.pem", []byte("theirs"), 0o600) },
		"its permissions": func() error {
			if runtime.GOOS == "windows" {
				t.Skip("Windows has no such permissions")
			}
			return os.Chmod("roots.pem", 0o640)
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Chdir(t.TempDir())
			r := &restorer{updater: updater{engine: &fakeEngine{s: &fakeStack{t: t}, dir: "."}}, snap: &snapshotFiles{}, held: map[string]folderFile{"roots.pem": {name: "roots.pem", gone: true}}}
			t.Cleanup(func() { syncDir = access.SyncDir })
			syncDir = func(string) error { return change() }
			if err := r.change(folderFile{name: "roots.pem", data: []byte("the snapshot's"), mode: 0o600}); err != nil {
				t.Fatal(err)
			}
			syncDir = access.SyncDir
			left, err := folderFile{name: "roots.pem"}.read()
			if err != nil {
				t.Fatal(err)
			}
			theirs, err := r.undoChanges()
			if now, readErr := (folderFile{name: "roots.pem"}).read(); err != nil || !slices.Equal(theirs, []string{"roots.pem"}) || readErr != nil || !left.is(now) {
				t.Errorf("going back answered %v, %v, and left %+v (%v)", theirs, err, now, readErr)
			}
		})
	}
}

// The bar goes into .env as it was read for it: one that somebody saved since stays.
func TestTheBarGoesOverNoSaveOfAMomentAgo(t *testing.T) {
	t.Chdir(t.TempDir())
	r := &restorer{snap: &snapshotFiles{dir: "/p/backups/x"}}
	env := folderFile{name: ".env", linked: true}
	for _, saved := range []bool{false, true} {
		if err := os.WriteFile(".env", []byte("A=1\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		now, err := env.read()
		if err != nil {
			t.Fatal(err)
		}
		want := "A=1\n" + restoreBarrier + "=/p/backups/x\n"
		if saved {
			want = "A=2\n"
			if err := os.WriteFile(".env", []byte(want), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		if err := r.barOver(now); (err != nil) != saved || read(t, ".env") != want {
			t.Errorf("saved meanwhile %v, it answered %v and left %q, want %q", saved, err, read(t, ".env"), want)
		}
	}
}
