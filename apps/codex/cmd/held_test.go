// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/scaffold"
)

// beforeTheLock has do run as another command that is through just before this one
// opens the folder's engine, once.
func beforeTheLock(t *testing.T, do func()) {
	t.Helper()
	before := openEngine
	t.Cleanup(func() { openEngine = before })
	openEngine = func(dir string) (stackEngine, error) {
		openEngine = before
		do()
		return before(dir)
	}
}

// A folder that another terminal makes while this one still checks the machine is the
// folder all the same: nothing is written where the command was started.
func TestTheFirstUpWritesIntoTheFolderThatAppearsMeanwhile(t *testing.T) {
	s := newFirstRunScenario(t)
	folder, started := filepath.Join(s.project, "made", "cyfr"), t.TempDir()
	t.Setenv(folderVar, folder)
	t.Chdir(started)
	saved := machine.selinux
	t.Cleanup(func() { machine.selinux = saved })
	machine.selinux = func(context.Context) (bool, error) {
		return false, os.MkdirAll(folder, 0o700)
	}
	if out, err := firstUp(t, false); err != nil {
		t.Fatalf("cyfr up: %v\n%s", err, out)
	}
	if left, err := os.ReadDir(started); err != nil || len(left) != 0 {
		t.Errorf("the folder it was started in holds %v (%v)", left, err)
	}
	for _, name := range []string{composeName, ".env"} {
		if !fileExists(filepath.Join(folder, name)) {
			t.Errorf("CYFR's folder holds no %s", name)
		}
	}
}

// So it is with an update, where the first run finishes while the release is looked up.
func TestAnUpdateTakesTheCYFRThatIsSetUpMeanwhile(t *testing.T) {
	s := newUpdateScenario(t, switched(shippedCompose(t)), nil)
	folder := filepath.Join(t.TempDir(), "made")
	t.Setenv(folderVar, folder)
	files := map[string]string{".env": read(t, ".env"), composeName: read(t, composeName), databaseFile: "a database"}
	latestRelease = func(context.Context) (string, error) {
		for name, text := range files {
			at := filepath.Join(folder, name)
			if err := errors.Join(os.MkdirAll(filepath.Dir(at), 0o700), os.WriteFile(at, []byte(text), 0o600)); err != nil {
				t.Fatal(err)
			}
		}
		return testVersion, nil
	}
	before := openEngine
	t.Cleanup(func() { openEngine = before })
	var at []string
	openEngine = func(dir string) (stackEngine, error) {
		here, err := filepath.Abs(dir)
		if err != nil {
			t.Fatal(err)
		}
		at = append(at, here)
		return before(dir)
	}
	if out, err := runCommand(t, t.Context(), "update", "--yes"); err != nil {
		t.Fatalf("cyfr update: %v\n%s", err, out)
	}
	for _, here := range at {
		if resolvedOr(here) != resolvedOr(folder) {
			t.Errorf("the update opened the stack of %s, and CYFR's folder is %s", here, folder)
		}
	}
	if s.engine.starts != 1 {
		t.Errorf("it was started %d times", s.engine.starts)
	}
}

// Two first runs make one CYFR: the one that comes second into the folder keeps the .env
// that is there, whoever wrote it, byte for byte.
func TestTwoFirstRunsMakeOneCYFR(t *testing.T) {
	newFirstRunScenario(t)
	askWith(t, false, strings.NewReader(""))
	original := fetchScaffold
	var first string
	fetchScaffold = func(ctx context.Context, version string) (scaffoldRelease, error) {
		fetchScaffold = original
		if err := initProject(t.Context(), initOptions{noPull: true}, io.Discard, io.Discard); err != nil {
			t.Fatal(err)
		}
		first = read(t, ".env")
		return original(ctx, version)
	}
	if err := initProject(t.Context(), initOptions{noPull: true}, io.Discard, io.Discard); err != nil {
		t.Fatal(err)
	}
	if envAssignments(".env")[access.InstanceVar] == "" || read(t, ".env") != first {
		t.Errorf("the second first run left .env as\n%s\nand the first had written\n%s", read(t, ".env"), first)
	}
}

// A first run that ends before its first write leaves no folder where there was none,
// and one that another command holds is left to it.
func TestAFirstRunThatFailsInTheFolderItMadeTakesItAway(t *testing.T) {
	s := newFirstRunScenario(t)
	folder := filepath.Join(s.project, "cyfr")
	t.Setenv(folderVar, folder)
	t.Chdir(t.TempDir())
	ships := fetchScaffold
	fetchScaffold = func(ctx context.Context, v string) (scaffoldRelease, error) {
		r, err := ships(ctx, v)
		return noWrite{r}, err
	}
	if _, err := firstUp(t, false); err == nil || !strings.Contains(err.Error(), "no room") || fileExists(folder) {
		t.Errorf("cyfr up answered %v, and CYFR's folder is there: %t", err, fileExists(folder))
	}
	fetchScaffold = ships
	beforeTheLock(t, func() {
		// As the engine leaves it in a folder that it holds.
		if err := os.MkdirAll(filepath.Join(folder, stateFolder), 0o700); err != nil {
			t.Fatal(err)
		}
		e, err := openEngine(folder)
		if err != nil {
			t.Fatal(err)
		}
		unlock, err := e.Lock("up")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(unlock)
	})
	if _, err := firstUp(t, false); err == nil || !strings.Contains(err.Error(), "Another cyfr command is running") || fileExists(filepath.Join(folder, ".env")) || !fileExists(folder) {
		t.Errorf("under another command's lock cyfr up answered %v", err)
	}
}

// noWrite is a release whose files find no room.
type noWrite struct{ scaffoldRelease }

func (noWrite) Write(bool) error { return errors.New("no room") }

// A start changes nothing of a folder that another command holds.
func TestUpChangesNothingUnderAnothersLock(t *testing.T) {
	for _, force := range []bool{false, true} {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.edit(scaffold.KeeperProfile, "older\n")
		before := treeOf(t, s.project)
		e, err := openEngine(".")
		if err != nil {
			t.Fatal(err)
		}
		unlock, err := e.Lock("update")
		if err != nil {
			t.Fatal(err)
		}
		err = upSetUp(t.Context(), initOptions{noPull: true, force: force}, io.Discard)
		if err == nil || !strings.Contains(err.Error(), "Another cyfr command is running (`update`)") {
			t.Errorf("force %t: cyfr up answered %v", force, err)
		}
		for name, text := range treeOf(t, s.project) {
			if before[name] != text {
				t.Errorf("force %t: cyfr up changed %s", force, name)
			}
		}
		unlock()
	}
}

// A backup holds the files of the stack that it stopped: what a command before it saved
// last, and nothing that is saved while it works, which ends it with no backup made.
func TestABackupHoldsTheFilesOfTheStackItStopped(t *testing.T) {
	for _, name := range []string{composeName, ".env"} {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		s.backupScaffold()
		saved := read(t, name) + "\n# saved by the command before\n"
		beforeTheLock(t, func() { s.edit(name, saved) })
		if _, err := s.backup(); err != nil {
			t.Fatal(err)
		}
		part := name
		if name == composeName {
			part = composePart
		}
		if got := read(t, filepath.Join(s.snapshotDir(), part)); got != saved {
			t.Errorf("the backup holds %q as %s", got, name)
		}

		s = newUpdateScenario(t, shippedCompose(t), nil)
		s.backupScaffold()
		out := &doneAt{at: "Making a backup in "}
		out.then = func() { s.edit(name, saved) }
		err := runBackup(t.Context(), out, out)
		if err == nil || !strings.Contains(err.Error(), name+" was saved during the backup") || !strings.Contains(err.Error(), "CYFR was started again") {
			t.Errorf("a save of %s meanwhile: cyfr backup answered %v", name, err)
		}
		if fileExists(filepath.Join(s.snapshotDir(), "snapshot.json")) || read(t, name) != saved {
			t.Errorf("a save of %s meanwhile: a whole backup was made, or the file is not as it was saved", name)
		}
	}
}

// An update that has found the release there already looks again under the lock.
func TestAnUpdateOnItsReleaseLooksAgainUnderTheLock(t *testing.T) {
	s := newUpdateScenario(t, switched(shippedCompose(t)), nil)
	older := string(shippedCompose(t))
	beforeTheLock(t, func() { s.edit(composeName, older) })
	_, err := s.run(t.Context())
	if want := "docker-compose.yml changed after cyfr update showed what it changes; nothing was changed. Run 'cyfr update' again"; err == nil || err.Error() != want {
		t.Errorf("the update answered %v, want %q", err, want)
	}
	if s.engine.starts != 0 || read(t, composeName) != older {
		t.Errorf("it started %d times, and docker-compose.yml is as it was saved: %t", s.engine.starts, read(t, composeName) == older)
	}
}

// What is saved while the images are pulled ends the update with nothing stopped.
func TestAFileSavedDuringThePullEndsTheUpdate(t *testing.T) {
	for name, text := range map[string]string{
		".env":      scenarioEnv + "# mine\n",
		composeName: string(shippedCompose(t)) + "# mine\n",
		caddyfile:   ":80\n",
	} {
		s := newUpdateScenario(t, shippedCompose(t), nil)
		out := &doneAt{at: "Pulling "}
		out.then = func() { s.edit(name, text) }
		err := runHomeUpdate(t.Context(), out, out, updateOptions{yes: true})
		if want := name + " was saved while cyfr update ran, so nothing was switched; CYFR was not stopped. Run 'cyfr update' again"; err == nil || err.Error() != want {
			t.Errorf("%s: the update answered %v, want %q", name, err, want)
		}
		if read(t, name) != text {
			t.Errorf("%s is not as it was saved", name)
		}
		s.nothingStopped()
		s.noBackups()
	}
}

// On the release already, an update with nobody to ask and no --yes starts nothing and
// says how things stand.
func TestAnUpdateThatNobodyConfirmsLeavesAStoppedCYFRStopped(t *testing.T) {
	s := newUpdateScenario(t, switched(shippedCompose(t)), nil)
	s.answer("ps.out", "")
	s.engine.status = access.Status{}
	askWith(t, false, strings.NewReader(""))
	before := treeOf(t, s.project)
	var out strings.Builder
	if err := runHomeUpdate(t.Context(), &out, io.Discard, updateOptions{}); err != nil {
		t.Fatal(err)
	}
	if want := "Your CYFR is on release " + testVersion + " already, so there is nothing to update. 'cyfr up' starts it if it is stopped.\n"; !strings.HasSuffix(out.String(), want) {
		t.Errorf("the update said %q, want %q at its end", out.String(), want)
	}
	s.nothingStopped()
	for name, text := range treeOf(t, s.project) {
		if before[name] != text {
			t.Errorf("the update changed %s", name)
		}
	}
}

// A CYFR that has never started is left to cyfr up, which alone makes the link that sets
// up its first administrator, also where it is of another release.
func TestAnUpdateOfACYFRThatNeverStartedSaysWhatSetsItUp(t *testing.T) {
	s := newUpdateScenario(t, switched(shippedCompose(t)), nil)
	s.fresh()
	out, err := s.run(t.Context())
	if want := "has never started. Run 'cyfr up', which starts it and prints the link that sets up its first administrator.\n"; err != nil || !strings.HasSuffix(out, want) {
		t.Errorf("on its release: %v\n%s", err, out)
	}
	s.nothingStopped()

	s = newUpdateScenario(t, shippedCompose(t), nil)
	s.fresh()
	out, err = s.run(t.Context())
	if err == nil || !strings.Contains(err.Error(), "nothing was changed. Run 'cyfr up --force', which puts that release's files in place, starts it and prints the link") || strings.Contains(out, "The update keeps everything") {
		t.Errorf("on another release: %v\n%s", err, out)
	}
	s.nothingStopped()
	if err := upForced(t); err != nil || s.engine.starts != 1 || read(t, composeName) != string(shippedCompose(t)) {
		t.Errorf("cyfr up --force, as it says, started it %d times: %v", s.engine.starts, err)
	}
}

// What a command gives to paste works in another terminal: it names CYFR's folder, where
// that is not the one it would be found in.
func TestWhatIsGivenToPasteNamesCYFRsFolder(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.backupScaffold()
	out, err := s.backup()
	if err != nil || !strings.Contains(out, "\n  "+folderVar+"="+s.project+" cyfr restore "+s.snapshotDir()+"\n") {
		t.Errorf("cyfr backup: %v\n%s", err, out)
	}

	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.answer("up.exit", "1")
	t.Chdir(t.TempDir())
	_, err = runCommand(t, t.Context(), "restore", r.dir)
	if err == nil || !strings.Contains(err.Error(), "Read CYFR's log with `docker compose --project-directory "+r.project+" logs "+access.CyfrService+"`") {
		t.Errorf("a restored CYFR that does not start: %v", err)
	}
}

// A restore goes on only over the CYFR its person was told of.
func TestARestoreGoesOnOnlyOverTheCYFRItShowed(t *testing.T) {
	for _, name := range []string{composeName, ".env"} {
		r := newRestoreScenario(t, shippedCompose(t), nil, nil)
		saved := read(t, name) + "# saved meanwhile\n"
		askWith(t, true, readerFunc(func(p []byte) (int, error) {
			r.edit(name, saved)
			return copy(p, filepath.Base(r.project)+"\n"), io.EOF
		}))
		personAtTerminal = func() bool { return true }
		calls := len(r.log())
		_, err := r.restore(true)
		if want := name + " changed after cyfr restore showed what it replaces; nothing was changed. Run `" + restoreCommand(r.dir) + "` again"; err == nil || err.Error() != want {
			t.Errorf("%s: cyfr restore answered %v, want %q", name, err, want)
		}
		if read(t, name) != saved {
			t.Errorf("%s is not as it was saved", name)
		}
		for _, call := range r.log()[calls:] {
			if strings.Contains(call, " stop") {
				t.Errorf("%s: it stopped CYFR: %s", name, call)
			}
		}
	}
}

// A restore that moves a CYFR here says so also where it took two goes, and .env is the
// snapshot's since the first.
func TestARestoreThatIsRunAgainStillSaysTheCYFRMoved(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	r.edit(".env", strings.Replace(string(r.live), testHomeLine, "CYFR_INSTANCE_ID=anotheranotheran\n", 1))
	r.answer("mark.exit", "1")
	if _, err := r.restore(false); err == nil || !strings.Contains(err.Error(), "could not be told that it was restored") {
		t.Fatalf("the first go: %v", err)
	}
	r.answer("mark.exit", "0")
	out, err := r.restore(false)
	if err != nil || !strings.Contains(out, restoredElsewhere) {
		t.Errorf("the second go: %v\n%s", err, out)
	}
}

// What is saved while CYFR stops ends the update there: no backup is made of files that
// no plan is for, and CYFR starts again as it was.
func TestAFileSavedDuringTheStopEndsTheUpdateBeforeTheBackup(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	saved := scenarioEnv + "# mine\n"
	out := &doneAt{at: "stopped caddy"}
	out.then = func() { s.edit(".env", saved) }
	err := runHomeUpdate(t.Context(), out, out, updateOptions{yes: true})
	if err == nil || !strings.HasPrefix(err.Error(), ".env was saved while cyfr update ran, so nothing was switched: run 'cyfr update' again") || !strings.Contains(err.Error(), "CYFR was started again as it was") {
		t.Errorf("the update answered %v", err)
	}
	if got := read(t, ".env"); got != saved {
		t.Errorf(".env is %q, want it as it was saved", got)
	}
	s.noBackups()
}

// takes is an engine whose Take has do happen.
type takes struct {
	stackEngine
	do func()
}

func (e takes) Take(ctx context.Context) error {
	e.do()
	return e.stackEngine.Take(ctx)
}

// Making the project the folder's may write its name into .env, which is no save of
// somebody's: the command goes on from .env with the name. Anything else there is one.
func TestTheProjectsNameInEnvIsNobodysSave(t *testing.T) {
	for _, run := range []struct {
		name string
		does func(*updateScenario) (string, error)
	}{
		{"cyfr update", func(s *updateScenario) (string, error) { return s.run(t.Context()) }},
		{"cyfr backup", (*updateScenario).backup},
	} {
		for _, mine := range []bool{false, true} {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			s.backupScaffold()
			project := projectName(s.project)
			lines := ""
			for _, line := range strings.SplitAfter(scenarioEnv, "\n") {
				if !strings.HasPrefix(line, access.ProjectVar+"=") {
					lines += line
				}
			}
			s.edit(".env", lines)
			before := openEngine
			t.Cleanup(func() { openEngine = before })
			openEngine = func(dir string) (stackEngine, error) {
				e, err := before(dir)
				return takes{e, func() {
					if err := access.EditEnvFile(".env", map[string]string{access.ProjectVar: project}, nil); err != nil {
						t.Error(err)
					}
					if mine {
						s.edit(".env", read(t, ".env")+"# mine\n")
					}
				}}, err
			}
			out, err := run.does(s)
			if mine {
				if want := ".env was saved as " + run.name + " began; nothing was changed. Run it again"; err == nil || err.Error() != want {
					t.Errorf("%s over a save at that moment answered %v, want %q", run.name, err, want)
				}
				s.noBackups()
			} else if err != nil {
				t.Errorf("%s: %v\n%s", run.name, err, out)
			} else if got := read(t, filepath.Join(s.snapshotDir(), ".env")); !strings.Contains(got, access.ProjectVar+"="+project) {
				t.Errorf("%s has .env without the project's name in the backup: %q", run.name, got)
			}
			openEngine = before
		}
	}
}
