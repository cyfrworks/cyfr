// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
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
						says = "Every file it had changed in CYFR's folder is as it was, except for " + name + ", which someone changed since and which stays so"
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
		if err == nil || !strings.Contains(out, "which were missing before, stay as they are, because someone changed them since.") {
			t.Errorf("%s: cyfr restore answered %v\n%s", name, err, out)
		}
		if got := treeOf(t, r.project)[filepath.Join(r.project, "roots.pem")]; got != left || got == "" {
			t.Errorf("%s: they were left %q and are %q", name, left, got)
		}
	}
}

// What a write came to is read from the file that is there, whatever the step that
// failed: as it was, as it was to be, as somebody made it meanwhile, or not to be told.
// One in its place that the disk did not confirm is that, and is a change all the same,
// as one is that cannot be told.
func TestWhatAFailedWriteCameTo(t *testing.T) {
	failed := errors.New("no such disk")
	places := func(then func(to string) error) func(from, to string) error {
		return func(from, to string) error {
			return errors.Join(access.ReplaceFile(from, to), then(to), failed)
		}
	}
	for name, c := range map[string]struct {
		replaces func(from, to string) error
		syncs    func(string) error
		made     bool
		left     string
		is       func(err error) bool
	}{
		"nothing failed":            {nil, nil, true, "after\n", func(err error) bool { return err == nil }},
		"not done":                  {func(string, string) error { return failed }, nil, false, "before\n", func(err error) bool { return errors.Is(err, failed) && !isThere(err) }},
		"done, and failed":          {places(func(string) error { return nil }), nil, true, "after\n", func(err error) bool { return err == nil }},
		"done, the disk unsure":     {nil, func(string) error { return failed }, true, "after\n", func(err error) bool { return isThere(err) && errors.As(err, new(unkept)) && errors.Is(err, failed) }},
		"somebody's":                {places(func(to string) error { return os.WriteFile(to, []byte("theirs\n"), 0o600) }), nil, false, "theirs\n", func(err error) bool { return errors.Is(err, errAnother) }},
		"no more a file that reads": {places(func(to string) error { return errors.Join(os.Remove(to), os.Mkdir(to, 0o700)) }), nil, true, "", func(err error) bool { return !isThere(err) && errors.As(err, new(unclear)) }},
	} {
		t.Run(name, func(t *testing.T) {
			t.Chdir(t.TempDir())
			if err := os.WriteFile(".env", []byte("before\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			env, err := folderFile{name: ".env", linked: true}.read()
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { replaceFile, syncDir = access.ReplaceFile, access.SyncDir })
			if c.replaces != nil {
				replaceFile = c.replaces
			}
			if c.syncs != nil {
				syncDir = c.syncs
			}
			next := env
			next.data = []byte("after\n")
			change, err := next.replace(env)
			if (change != nil) != c.made || !c.is(err) {
				t.Errorf("it answered a change, %v, and %v", change != nil, err)
			}
			if c.left != "" && read(t, ".env") != c.left {
				t.Errorf("the file is %q", read(t, ".env"))
			}
		})
	}
}

// untold has the next write of the file called name fail, once it is done or before
// that, and the file not read from then on, until what it answers is called. Only a
// person's own file that is there already is given another so that it can be done.
func untold(t *testing.T, name string, done bool) (reads func()) {
	t.Helper()
	at, aside := "", filepath.Join(t.TempDir(), "aside")
	// hide puts a folder in the file's place.
	hide := func(file string) error {
		at = file
		if err := os.Rename(at, aside); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
		return os.Mkdir(at, 0o700)
	}
	t.Cleanup(func() { looking, replaceFile = func(string) {}, access.ReplaceFile })
	if done {
		replaceFile = func(from, to string) error {
			if at != "" || filepath.Base(to) != name {
				return access.ReplaceFile(from, to)
			}
			return errors.Join(access.ReplaceFile(from, to), hide(to), errors.New("no such disk"))
		}
	} else {
		looking = func(file string) {
			if at != "" || file != name {
				return
			}
			if err := hide(file); err != nil {
				t.Error(err)
			}
		}
	}
	return func() {
		t.Helper()
		if at == "" {
			t.Fatalf("%s was not written", name)
		}
		err := os.Remove(at)
		if fileExists(aside) {
			err = errors.Join(err, os.Rename(aside, at))
		}
		if err != nil {
			t.Fatal(err)
		}
	}
}

// Going back sees to a write that could not be told from none: it fails while the
// file does not read, and once it does, the file is what it was before, whether the
// write was done or not.
func TestAWriteThatCannotBeToldIsSettledAsItIsUndone(t *testing.T) {
	for _, before := range []string{"before\n", "<absent>"} {
		for _, done := range []bool{true, false} {
			if done && before == "<absent>" {
				continue
			}
			t.Run(fmt.Sprintf("%q, done: %t", before, done), func(t *testing.T) {
				t.Chdir(t.TempDir())
				if before != "<absent>" {
					if err := os.WriteFile(caddyfile, []byte(before), 0o600); err != nil {
						t.Fatal(err)
					}
				}
				held := theFile(t, folderFile{name: caddyfile, linked: true})
				reads := untold(t, caddyfile, done)
				change, err := folderFile{name: caddyfile, data: []byte("after\n"), mode: 0o600, linked: true}.replace(held)
				if change == nil || !errors.As(err, new(unclear)) {
					t.Fatalf("it answered a change, %v, and %v", change != nil, err)
				}
				if undone, err := change.undo(); undone || err == nil {
					t.Errorf("while it does not read, going back answered %v, %v", undone, err)
				}
				reads()
				if undone, err := change.undo(); !undone || err != nil || read(t, caddyfile) != before {
					t.Errorf("going back answered %v, %v, and left %q", undone, err, read(t, caddyfile))
				}
			})
		}
	}
}

// A restore that cannot tell whether a file is the backup's does not say that every
// file is as it was: CYFR stays blocked from starting, every other file is as it was,
// and the restore run again, as it says, goes through.
func TestARestoreIsBarredByAWriteThatCannotBeTold(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the scenario's docker is a shell script")
	}
	_, files := lateScenario(t, false)
	for _, name := range files {
		t.Run(filepath.ToSlash(name), func(t *testing.T) {
			r, _ := lateScenario(t, false)
			before := treeOf(t, r.project)
			reads := untold(t, name, name == ".env" || name == composeName)
			out, err := r.restore(true)
			if err == nil {
				t.Fatalf("it went through\n%s", out)
			}
			for _, want := range []string{"cyfr cannot tell whether ", "Not all files in CYFR's folder could be put back as they were (", "so some may be the backup's", "Run `" + restoreCommand(r.dir) + "` again"} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("it does not say %q:\n%v", want, err)
				}
			}
			if strings.Contains(err.Error(), "is as it was") {
				t.Errorf("it says of files that they are as they were:\n%v", err)
			}
			if _, barred := restoreBarred(".env"); !barred {
				t.Error("nothing bars the start")
			}
			if r.hasCall("ENGINE start") {
				t.Errorf("CYFR was started:\n%s", strings.Join(r.log(), "\n"))
			}
			reads()
			after := treeOf(t, r.project)
			for _, other := range files {
				if at := filepath.Join(r.project, other); other != name && other != ".env" && before[at] != after[at] {
					t.Errorf("%s was %q and is %q", other, before[at], after[at])
				}
			}
			if out, err := r.restore(true); err != nil {
				t.Errorf("run again it answered %v\n%s", err, out)
			}
		})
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
	if err := r.change(folderFile{name: caddyfile, data: []byte("the backup's"), mode: 0o600, linked: true}); err == nil || len(r.changes) != 0 || read(t, caddyfile) != "late" {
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
			if err := r.change(folderFile{name: "roots.pem", data: []byte("the backup's"), mode: 0o600}); err != nil {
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
