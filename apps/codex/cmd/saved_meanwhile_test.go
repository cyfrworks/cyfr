// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/apparmor"
)

// savedAsLooked saves text over the file name as an editor does, by a rename, once,
// right before the command looks at that file a last time.
func savedAsLooked(t *testing.T, name, text string) {
	t.Helper()
	asLooked(t, name, func() {
		if err := errors.Join(os.WriteFile("editor", []byte(text), 0o600), os.Rename("editor", name)); err != nil {
			t.Error(err)
		}
	})
}

// asLooked calls do once, right before the command looks at the file name a last
// time.
func asLooked(t *testing.T, name string, do func()) {
	t.Helper()
	before, done := looking, false
	looking = func(at string) {
		if at == name && !done {
			done = true
			do()
		}
	}
	t.Cleanup(func() {
		looking = before
		if !done {
			t.Errorf("nothing looked at %s", name)
		}
	})
}

func theFile(t *testing.T, f folderFile) folderFile {
	t.Helper()
	now, err := f.read()
	if err != nil {
		t.Fatal(err)
	}
	return now
}

// Whatever a restore or an update makes of a file of CYFR's folder, and on the way
// back too, what somebody saves while its successor is written stays, by its bytes
// and by its permissions alone, and no file is left beside it.
func TestAFileSavedWhileItsSuccessorIsWrittenStays(t *testing.T) {
	for _, linked := range []bool{true, false} {
		name := map[bool]string{true: caddyfile, false: "roots.pem"}[linked]
		snapshots := folderFile{name: name, data: []byte("the backup's"), mode: 0o600, linked: linked}
		none := folderFile{name: name, gone: true, linked: linked}
		for what, c := range map[string]struct {
			before string // "" for none
			to     folderFile
			back   bool
		}{
			"it is new":                {"", snapshots, false},
			"it is replaced":           {"before", snapshots, false},
			"it is taken away":         {"before", none, false},
			"it is put back":           {"before", snapshots, true},
			"it is taken away again":   {"", snapshots, true},
			"what was gone comes back": {"before", none, true},
		} {
			for how, save := range map[string]func(t *testing.T){
				"saved": func(t *testing.T) { savedAsLooked(t, name, "mine") },
				"given other permissions": func(t *testing.T) {
					asLooked(t, name, func() {
						if err := os.Chmod(name, 0o640); err != nil {
							t.Error(err)
						}
					})
				},
			} {
				there := c.before != "" != c.back
				if c.back && c.to.gone {
					there = false
				} else if c.back {
					there = true
				}
				if how != "saved" && (!there || runtime.GOOS == "windows") {
					continue
				}
				t.Run(name+", "+what+", "+how, func(t *testing.T) {
					t.Chdir(t.TempDir())
					if c.before != "" {
						if err := os.WriteFile(name, []byte(c.before), 0o600); err != nil {
							t.Fatal(err)
						}
					}
					held := theFile(t, none)
					var change *fileChange
					var err error
					if c.back {
						if change, err = c.to.replace(held); err != nil || change == nil {
							t.Fatalf("the change answered %v, %v", change, err)
						}
					}
					was := theFile(t, none)
					save(t)
					if c.back {
						if undone, err := change.undo(); undone || err != nil {
							t.Errorf("going back answered %t, %v", undone, err)
						}
					} else if change, err = c.to.replace(held); change != nil || !errors.Is(err, errAnother) {
						t.Errorf("it answered %v, %v", change, err)
					}
					want := folderFile{data: []byte("mine"), mode: 0o600}
					if how != "saved" {
						want.data, want.mode = was.data, 0o640
					}
					if now := theFile(t, none); now.gone || string(now.data) != string(want.data) || runtime.GOOS != "windows" && now.mode != want.mode {
						t.Errorf("there is %q with %o now, gone %t", now.data, now.mode, now.gone)
					}
					if all, err := os.ReadDir("."); err != nil || len(all) != 1 {
						t.Errorf("the folder holds %v (%v)", all, err)
					}
				})
			}
		}

		// Where nothing was, no system lets a file made since be written over.
		t.Run(name+", made after the last look", func(t *testing.T) {
			t.Chdir(t.TempDir())
			if err := errors.Join(os.WriteFile(".tmp", []byte("the backup's"), 0o600), os.WriteFile(name, []byte("mine"), 0o600)); err != nil {
				t.Fatal(err)
			}
			if err := snapshots.give(".tmp", name, true); !errors.Is(err, fs.ErrExist) || read(t, name) != "mine" {
				t.Errorf("it answered %v and left %q", err, read(t, name))
			}
		})
	}
}

// What the restore notes as its own is the file it prepared: one whose permissions
// somebody changes as soon as it is there is not taken away.
func TestAFileChangedAsSoonAsItIsThereIsTheirs(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Windows has no such permissions")
	}
	t.Chdir(t.TempDir())
	f := folderFile{name: "roots.pem", data: []byte("the backup's"), mode: 0o600, plain: true, saved: true}
	for range 12 {
		changed := make(chan error, 1)
		go func() {
			for end := time.Now().Add(5 * time.Second); time.Now().Before(end); runtime.Gosched() {
				if err := os.Chmod(f.name, 0o640); !errors.Is(err, fs.ErrNotExist) {
					changed <- err
					return
				}
			}
			changed <- errors.New("it never came")
		}()
		change, err := f.replace(folderFile{gone: true})
		if failed := <-changed; failed != nil || err != nil {
			t.Fatal(failed, err)
		}
		if change.left.mode != 0o600 {
			t.Errorf("it was left with %o", change.left.mode)
		}
		if undone, err := change.undo(); undone || err != nil || !fileExists(f.name) {
			t.Fatalf("going back answered %t, %v", undone, err)
		}
		if err := os.Remove(f.name); err != nil {
			t.Fatal(err)
		}
	}
}

// Where somebody saves .env as the bar goes into it, their save stays, the restore's
// own record bars the start, and it is said that docker compose is not barred.
func TestTheBarStandsInItsRecordWhereEnvIsSavedMeanwhile(t *testing.T) {
	t.Chdir(t.TempDir())
	if err := os.WriteFile(".env", []byte("A=1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	r := &restorer{snap: &snapshotFiles{dir: "/p/backups/x"}}
	savedAsLooked(t, ".env", "A=2\n")
	if said := r.barSaid(); !strings.Contains(said, "cyfr does not start it. The block could not be written into .env too (.env was changed a moment ago by someone else, and stays as it is)") {
		t.Errorf("it says %q", said)
	}
	if by, in := standingBar(".env"); by != "/p/backups/x" || in != access.RestoreRecord || read(t, ".env") != "A=2\n" {
		t.Errorf("the bar of %q stands in %q, and .env holds %q", by, in, read(t, ".env"))
	}
}

// caddySwitch is an update at the switch of a Caddyfile that holds before, "" for
// none.
func caddySwitch(t *testing.T, before string) *updater {
	t.Helper()
	t.Chdir(t.TempDir())
	if before != "" {
		if err := errors.Join(os.WriteFile(caddyfile, []byte(before), 0o644), os.Chmod(caddyfile, 0o644)); err != nil {
			t.Fatal(err)
		}
	}
	return &updater{out: io.Discard, version: testVersion, scaffold: releaseFiles{caddyfile: []byte("the release's\n")}, snapshot: t.TempDir(),
		caddy: theFile(t, folderFile{name: caddyfile, linked: true})}
}

func TestAnUpdateLeavesACaddyfileSavedMeanwhile(t *testing.T) {
	for name, before := range map[string]string{"one that was there": "before\n", "none": ""} {
		t.Run(name+", there", func(t *testing.T) {
			u := caddySwitch(t, before)
			savedAsLooked(t, caddyfile, "mine")
			if err := u.switchCaddyfile(); err == nil || !strings.Contains(err.Error(), "Caddyfile changed while cyfr update ran") || read(t, caddyfile) != "mine" {
				t.Errorf("the switch answered %v and left %q", err, read(t, caddyfile))
			}
			if err := u.putCaddyfileBack(); err != nil || read(t, caddyfile) != "mine" || fileExists(filepath.Join(u.snapshot, laidRecord)) {
				t.Errorf("going back answered %v and left %q", err, read(t, caddyfile))
			}
		})
		t.Run(name+", and back", func(t *testing.T) {
			u := caddySwitch(t, before)
			if err := u.switchCaddyfile(); err != nil || read(t, caddyfile) != "the release's\n" {
				t.Fatalf("the switch answered %v and left %q", err, read(t, caddyfile))
			}
			var out strings.Builder
			u.out = &out
			savedAsLooked(t, caddyfile, "mine")
			if err := u.putCaddyfileBack(); err != nil || read(t, caddyfile) != "mine" || !strings.Contains(out.String(), "Caddyfile stays as it is") {
				t.Errorf("going back answered %v, left %q and said %q", err, read(t, caddyfile), out.String())
			}
		})
		t.Run(name+", its permissions as the disk is waited for", func(t *testing.T) {
			if runtime.GOOS == "windows" {
				t.Skip("Windows has no such permissions")
			}
			u := caddySwitch(t, before)
			t.Cleanup(func() { syncDir = access.SyncDir })
			syncDir = func(string) error { return os.Chmod(caddyfile, 0o600) }
			if err := u.switchCaddyfile(); err != nil {
				t.Fatal(err)
			}
			syncDir = access.SyncDir
			if err := u.putCaddyfileBack(); err != nil || read(t, caddyfile) != "the release's\n" {
				t.Errorf("going back answered %v and left %q", err, read(t, caddyfile))
			}
		})
	}
}

// A Caddyfile that may be the release's is seen to as one that is: while it does not
// read, going back fails, and the snapshot has it for the update's, so that a restore
// of that takes it away; once it reads, it is what it was, and nobody is said to
// have changed it.
func TestACaddyfileThatCannotBeToldIsPutBack(t *testing.T) {
	for _, before := range []string{"", "before"} {
		for _, done := range []bool{true, false} {
			if done && before == "" {
				continue
			}
			t.Run(fmt.Sprintf("%q, done: %t", before, done), func(t *testing.T) {
				u := caddySwitch(t, before)
				var out strings.Builder
				u.out = &out
				reads := untold(t, caddyfile, done)
				if err := u.switchCaddyfile(); !errors.As(err, new(unclear)) {
					t.Fatalf("the switch answered %v", err)
				}
				if err := u.putCaddyfileBack(); err == nil || fileExists(filepath.Join(u.snapshot, laidRecord)) != (before == "") {
					t.Errorf("while it does not read, going back answered %v, and the record is there: %v", err, fileExists(filepath.Join(u.snapshot, laidRecord)))
				}
				reads()
				if err := u.putCaddyfileBack(); err != nil || read(t, caddyfile) != cmp.Or(before, "<absent>") || fileExists(filepath.Join(u.snapshot, laidRecord)) || out.String() != "" {
					t.Errorf("going back answered %v, left %q and said %q", err, read(t, caddyfile), out.String())
				}
			})
		}
	}
}

// The old stack does not start beside a file of the switch that may be the release's.
func TestAnUpdateDoesNotStartBesideAFileItCannotTell(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("the scenario's docker is a shell script")
	}
	for name, says := range map[string]string{
		".env":    ".env could not be put back as it was (",
		caddyfile: "The files of the release you had could not be put back from the backup (",
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.caddyfiles = map[string]string{"0.8.0": theCaddyfile, "0.9.0": theCaddyfile + "# new\n"}
			askWith(t, false, strings.NewReader(""))
			reads := func() { t.Error("nothing was written") }
			s.onScaffold = func() { reads = untold(t, name, true) }
			out, err := s.run(t.Context())
			reads()
			if err == nil {
				t.Fatalf("it went through\n%s", out)
			}
			for _, want := range []string{"cyfr cannot tell whether " + name + " was changed (", says, "), so CYFR is left stopped. Restore the backup with:\n", "cyfr restore " + s.snapshotDir()} {
				if !strings.Contains(err.Error(), want) {
					t.Errorf("it does not say %q:\n%v", want, err)
				}
			}
			if s.hasCall("ENGINE start") {
				t.Errorf("CYFR was started:\n%s", strings.Join(s.log(), "\n"))
			}
		})
	}
}

// The switch is for the .env that the plan was made from and the snapshot holds. One
// that was saved since, or taken away, whatever is in it, refuses the switch: it
// stays as it is, and the old stack starts again.
func TestAnEnvSavedBeforeTheSwitchRefusesIt(t *testing.T) {
	const now = "LOCUS_TEST=old\n"
	for name, c := range map[string]struct{ start, next, mine string }{
		"a comment":                      {now, "LOCUS_TEST=new\n", now + "# mine\n"},
		"a default assigned twice":       {now, "LOCUS_TEST=new\n", "LOCUS_TEST=mine\n" + now},
		"both of two removed":            {"LOCUS_TEST=mine\n" + now, "LOCUS_TEST=new\n", "# removed both\n"},
		"an empty default removed":       {"LOCUS_TEST=\n", "LOCUS_TEST=new\n", "# removed\n"},
		"a retired setting changed":      {now, "", "LOCUS_TEST=mine\n"},
		"a default changed":              {now, "LOCUS_TEST=new\n", "LOCUS_TEST=mine\n"},
		"its line ends":                  {now, "LOCUS_TEST=new\n", "LOCUS_TEST=old\r\n"},
		"with nothing to change in it":   {appArmorEnv + "=" + apparmor.ProfileName + "\n", "", appArmorEnv + "=" + apparmor.ProfileName + "\n# mine\n"},
		"the file taken away":            {now, "LOCUS_TEST=new\n", ""},
		"as the changed one takes place": {now, "LOCUS_TEST=new\n", now + "# mine\n"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.examples = map[string]string{"0.8.0": c.start, "0.9.0": c.next}
			if strings.HasPrefix(c.start, appArmorEnv) {
				s.examples["0.8.0"], s.examples["0.9.0"] = now, now
			}
			s.edit(".env", scenarioEnv+c.start)
			s.chmod(".env", 0o600)
			save := func() {
				if s.edit(".env", scenarioEnv+c.mine); c.mine == "" {
					s.lose(".env")
				}
			}
			if s.onScaffold = save; strings.HasPrefix(name, "as the changed") {
				s.onScaffold = nil
				asLooked(t, ".env", save)
			}
			askWith(t, false, strings.NewReader(""))
			out, err := s.run(context.Background())
			if err == nil || !strings.HasPrefix(err.Error(), ".env was saved while cyfr update ran, so nothing was switched: run 'cyfr update' again; the files of the release you had were put back") {
				t.Fatalf("the update answered %v\n%s", err, out)
			}
			want := scenarioEnv + c.mine
			if c.mine == "" {
				want = "<absent>"
			} else if !strings.Contains(err.Error(), "CYFR was started again as it was; docker-compose.yml is unchanged") {
				t.Errorf("the update answered %v", err)
			}
			if got := read(t, ".env"); got != want {
				t.Errorf(".env holds\n%s\nwant\n%s", got, want)
			}
			if got := read(t, filepath.Join(s.snapshotDir(), ".env")); got != scenarioEnv+c.start {
				t.Errorf("the backup's .env holds\n%s", got)
			}
			s.composeUnchanged()
			if !s.hasCall("ENGINE start") {
				t.Error("the old stack was not started again")
			}
			if c.mine == "" {
				return
			}
			// Typed again it is for the file as it was saved.
			looking, s.onScaffold = func(string) {}, nil
			if err := os.RemoveAll(s.snapshotDir()); err != nil {
				t.Fatal(err)
			}
			if out, err := s.run(context.Background()); err != nil || read(t, filepath.Join(s.snapshotDir(), ".env")) != want {
				t.Errorf("typed again, the update answered %v\n%s", err, out)
			}
		})
	}
}

// An update that is taken back leaves what somebody saved in .env once the switch had
// written its settings there: those alone are as they were, by the lines as they were
// written, and one that somebody set since is as they set it.
func TestAnUpdateTakenBackLeavesWhatWasSavedInEnv(t *testing.T) {
	const theirs = "# saved while the update ran\nLOCUS_MINE=5\n"
	lines := "LOCUS_RETIRED=\"${LOCUS_MINE}/was\" # mine\nLOCUS_DEFAULTED=old\nLOCUS_LATER=old\nLOCUS_MINE=4\n"
	back := func(t *testing.T, prepare func(s *updateScenario)) (string, string) {
		t.Helper()
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.examples = map[string]string{
			"0.8.0": "LOCUS_RETIRED=\nLOCUS_DEFAULTED=old\nLOCUS_LATER=old\n",
			"0.9.0": "LOCUS_DEFAULTED=new\nLOCUS_LATER=new\n",
		}
		s.edit(".env", scenarioEnv+lines)
		s.chmod(".env", 0o600)
		prepare(s)
		askWith(t, false, strings.NewReader(""))
		out, err := s.run(context.Background())
		if err == nil || !strings.Contains(err.Error(), "docker-compose.yml changed while cyfr update ran") {
			t.Fatalf("the update answered %v\n%s", err, out)
		}
		return read(t, ".env"), out
	}
	crlf := func(text string) string {
		return strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\n", "\r\n")
	}
	composeSaved := func(s *updateScenario, more func()) {
		asLooked(s.t, composeName, func() {
			s.edit(composeName, read(s.t, composeName)+"\n# saved while the update ran\n")
			more()
		})
	}

	t.Run("after it", func(t *testing.T) {
		env, out := back(t, func(s *updateScenario) {
			composeSaved(s, func() {
				now := read(t, ".env")
				if strings.Contains(now, "LOCUS_RETIRED") || !strings.Contains(now, "LOCUS_LATER=new\n") {
					t.Errorf("the switch made .env\n%s", now)
				}
				s.edit(".env", strings.Replace(now, "LOCUS_LATER=new", "LOCUS_LATER=mine", 1)+theirs)
			})
		})
		for _, want := range []string{theirs, "\nLOCUS_RETIRED=\"${LOCUS_MINE}/was\" # mine\n", "\nLOCUS_DEFAULTED=old\n", "\nLOCUS_LATER=mine\n"} {
			if !strings.Contains(env, want) {
				t.Errorf(".env has no %q:\n%s", want, env)
			}
		}
		if strings.Contains(env, appArmorEnv) != strings.Contains(scenarioEnv, appArmorEnv) || strings.Contains(env, "=new") {
			t.Errorf("a setting the update wrote stays:\n%s", env)
		}
		if said := ".env stays as someone saved it after the update had changed it. The settings that the update wrote there are back as they were, except for LOCUS_LATER, which they set themselves.\n"; !strings.Contains(out, said) {
			t.Errorf("it does not say %q:\n%s", said, out)
		}
	})
	for name, was := range map[string]func(string) string{"with other line ends": func(text string) string { return text }, "all of it with those": crlf} {
		t.Run(name, func(t *testing.T) {
			env, out := back(t, func(s *updateScenario) {
				s.edit(".env", was(scenarioEnv+lines))
				composeSaved(s, func() { s.edit(".env", crlf(read(t, ".env")+theirs)) })
			})
			if !strings.Contains(env, crlf(theirs)) || strings.Contains(env, "=new") || strings.Contains(env, appArmorEnv) != strings.Contains(scenarioEnv, appArmorEnv) ||
				!strings.Contains(env, "\nLOCUS_DEFAULTED=old") || !strings.Contains(env, "\nLOCUS_RETIRED=\"${LOCUS_MINE}/was\" # mine") {
				t.Errorf(".env holds %q", env)
			}
			for _, line := range strings.SplitAfter(crlf(scenarioEnv), "\n") {
				if !strings.Contains(env, line) {
					t.Errorf(".env has no %q as it was saved", line)
				}
			}
			if !strings.Contains(out, "are back as they were.\n") {
				t.Errorf("it says that a setting is somebody's:\n%s", out)
			}
		})
	}
	t.Run("and once more as it is put back", func(t *testing.T) {
		env, _ := back(t, func(s *updateScenario) {
			composeSaved(s, func() {
				s.edit(".env", read(t, ".env")+theirs)
				savedAsLooked(t, ".env", read(t, ".env")+"# and again\n")
			})
		})
		if !strings.Contains(env, theirs+"# and again\n") || strings.Contains(env, "=new") || !strings.Contains(env, "LOCUS_RETIRED") {
			t.Errorf(".env holds\n%s", env)
		}
	})
}

// A docker-compose.yml whose place on the disk is not sure is the person's again, so
// the old stack starts under it.
func TestAComposeFileThatDidNotReachTheDiskIsPutBack(t *testing.T) {
	t.Chdir(t.TempDir())
	if err := os.WriteFile(composeName, []byte("before\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	u := &updater{out: io.Discard, version: testVersion, snapshot: "s", compose: &composePlan{release: []byte("the release's\n")}}
	var err error
	if u.compose.file, err = readCompose(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { syncDir = access.SyncDir })
	failed := errors.New("no such disk")
	syncDir = func(string) error { return failed }
	if err := u.switchCompose(); !errors.Is(err, failed) || read(t, composeName) != "before\n" {
		t.Errorf("the switch answered %v and left %q", err, read(t, composeName))
	}
	syncDir = access.SyncDir
	savedAsLooked(t, composeName, "mine\n")
	if err := u.switchCompose(); err == nil || !strings.Contains(err.Error(), "docker-compose.yml changed while cyfr update ran") || read(t, composeName) != "mine\n" {
		t.Errorf("the switch answered %v and left %q", err, read(t, composeName))
	}
}
