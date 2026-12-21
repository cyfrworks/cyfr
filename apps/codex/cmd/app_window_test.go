// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/release"
)

// The app's look finds the release cyfr update would go to, only where it is
// newer than this app, and asks nothing for a development build. It touches
// no road and starts nothing.
func TestTheAppsLookFindsOnlyANewerRelease(t *testing.T) {
	unread := errors.New("dial tcp: no route to host")
	for name, c := range map[string]struct {
		current, latest string
		latestErr       error
		found           string
		err             error
		lookups         int
	}{
		"newer":       {"0.9.0", "0.10.0", nil, "0.10.0", nil, 1},
		"newest":      {"0.10.0", "0.10.0", nil, "", nil, 1},
		"past newest": {"0.11.0-alpha.1", "0.10.0", nil, "", nil, 1},
		"none newer":  {"0.9.0", "", release.ErrNoRelease, "", nil, 1},
		"unreadable":  {"0.9.0", "", unread, "", unread, 1},
		"development": {"dev", "0.10.0", nil, "", nil, 0},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAppScenario(t, c.current, c.latest, c.current)
			lookups := 0
			latestRelease = func(context.Context) (string, error) { lookups++; return c.latest, c.latestErr }
			found, err := windowLook(context.Background())
			if found != c.found || !errors.Is(err, c.err) || lookups != c.lookups || len(a.log) != 0 || len(a.fetched) != 0 {
				t.Fatalf("found %q (%v) in %d lookups, the road asked %q, fetched %v", found, err, lookups, a.log, a.fetched)
			}
		})
	}
}

// CYFR_NO_UPDATE_CHECK, which turns off the program's own check, turns off
// the app's looking by itself.
func TestTheAppsLookingByItselfHasTheProgramsOffSwitch(t *testing.T) {
	for value, looks := range map[string]bool{"": true, "1": false, "no": false} {
		t.Setenv("CYFR_NO_UPDATE_CHECK", value)
		if got := newDesktopService(context.Background(), t.TempDir(), t.TempDir(), nil).LooksItself; got != looks {
			t.Errorf("with CYFR_NO_UPDATE_CHECK=%q the app looks by itself: %v", value, got)
		}
	}
}

// A CYFR is behind the app where its compose file runs an earlier release,
// by that file alone.
func TestACYFRIsBehindTheAppByItsComposeFile(t *testing.T) {
	newAppScenario(t, "0.10.0", "0.10.0", "0.10.0")
	for image, behind := range map[string]bool{"cyfr:0.9.0": true, "cyfr:0.10.0": false, "cyfr:0.11.0": false, "cyfr:latest": false} {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, "docker-compose.yml"), []byte("services:\n  cyfr:\n    image: ghcr.io/cyfrworks/"+image+"\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if got := windowBehind(dir); got != behind {
			t.Errorf("a CYFR of %s is behind release 0.10.0: %v", image, got)
		}
	}
	if windowBehind(t.TempDir()) {
		t.Error("a folder with no CYFR is behind")
	}
}

// A press on Update app starts the update to the release it showed, once
// the road's elevation, all the transaction asks before the app closes, is
// given, asking nothing, and given back.
func TestThePressStartsTheUpdateToTheReleaseShown(t *testing.T) {
	a := newAppScenario(t, "0.9.0", "0.10.0", "0.9.0")
	p := windowOffer(context.Background(), desktop.StepApp, "0.10.0", "/home/ada/cyfr")
	if want := (desktop.UpdatePlan{Step: desktop.StepApp, Args: []string{"update", "--version", "0.10.0"}}); !reflect.DeepEqual(p, want) {
		t.Fatalf("offered %+v, want %+v", p, want)
	}
	if !reflect.DeepEqual(a.log, []string{"elevate cyfr update --version 0.10.0, asking nothing"}) || a.road.released != 1 {
		t.Fatalf("the road was asked %q, its elevation given back %d times", a.log, a.road.released)
	}
	if ran, _ := os.ReadFile(a.ran); len(ran) != 0 {
		t.Fatalf("the offer ran %s", ran)
	}
}

// Where the transaction would refuse before the app closes, the person gets
// the command to run in a terminal, or, where their account may not run it
// there either, is told so. Nothing starts.
func TestWhereTheRunWouldRefuseThePersonGetsTheCommand(t *testing.T) {
	for _, c := range []struct {
		system string
		groups []string
		want   desktop.UpdatePlan
	}{
		{"linux", []string{"sudo"}, desktop.UpdatePlan{Says: []string{"This computer needs your password to update the app. Run this in a terminal:"}, Terminal: "cyfr update --version 0.10.0"}},
		{"linux", []string{"users"}, desktop.UpdatePlan{Refused: "Only an administrator of this computer can update the app.", Details: "refused"}},
		{"darwin", nil, desktop.UpdatePlan{Says: []string{"This account may not change the app. Run this in a terminal:"}, Terminal: "sudo cyfr update --version 0.10.0"}},
	} {
		a := newAppScenario(t, "0.9.0", "0.10.0", "0.9.0")
		a.machine.system, a.machine.administrator = c.system, c.groups
		a.road.elevateErr = errors.New("refused")
		p := windowOffer(context.Background(), desktop.StepApp, "0.10.0", "")
		if !reflect.DeepEqual(p, c.want) || !reflect.DeepEqual(a.log, []string{"elevate cyfr update --version 0.10.0, asking nothing"}) {
			t.Errorf("on %s in %v: offered %+v, the road asked %q", c.system, c.groups, p, a.log)
		}
	}
}

// A Homebrew install's app is updated by brew, never by the system's road.
func TestTheCaskInstallIsUpdatedByBrew(t *testing.T) {
	a := newAppScenario(t, "0.9.0", "0.10.0", "0.9.0")
	caskInstalled = func() bool { return true }
	if p := windowOffer(context.Background(), desktop.StepApp, "0.10.0", ""); p.Step != desktop.StepApp || len(a.log) != 0 {
		t.Fatalf("offered %+v, the system's road asked %q", p, a.log)
	}
}

// standInSelf makes the app's own cyfr a script that records each run's
// folder, the CYFR_FOLDER it was given, and arguments in log and answers as script says.
func standInSelf(t *testing.T, script string) (log string) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("the stand-in cyfr is a shell script")
	}
	dir := t.TempDir()
	log = filepath.Join(dir, "log")
	self := filepath.Join(dir, "cyfr")
	if err := os.WriteFile(self, []byte("#!/bin/sh\necho \"$CYFR_FOLDER|$*\" >> '"+log+"'\n"+script), 0o755); err != nil {
		t.Fatal(err)
	}
	selfExecutable = func() (string, error) { return self, nil }
	return log
}

// A press on Update CYFR asks the question this release's own cyfr update
// works out in that CYFR's folder (--offer): its sentences, the whole change
// as details, and a yes that makes it only as read for it (--confirmed). It
// asks nothing of the app's own road. A CYFR on its release has none, and an
// answer that cannot be read, or a refusal, is said with why, whole.
func TestThePressOnTheCYFRsUpdateAsksItsQuestion(t *testing.T) {
	a := newAppScenario(t, "0.10.0", "0.11.0", "0.10.0")
	project := t.TempDir()
	answer := func(s shownChange) string {
		line, _ := json.Marshal(s)
		return "echo 'Verifying the manifest of release 0.10.0...'\nprintf '%s\\n' '" + strings.ReplaceAll(string(line), "'", `'\''`) + "'\n"
	}
	offered := func() desktop.UpdatePlan {
		return windowOffer(context.Background(), desktop.StepStack, "", project)
	}
	change := shownChange{Change: "\nThis CYFR is on release 0.9.0.\n  cyfr: a → b\n", Says: []string{"Nobody can use it."}, Confirmation: "c0ffee"}
	log := standInSelf(t, answer(change))
	want := desktop.UpdatePlan{Step: desktop.StepStack, Title: "Update CYFR to 0.10.0?", Says: change.Says, Details: "This CYFR is on release 0.9.0.\n  cyfr: a → b",
		Dir: project, Args: []string{"update", "--version", "0.10.0", "--confirmed", "c0ffee"}}
	if p := offered(); !reflect.DeepEqual(p, want) {
		t.Fatalf("offered %+v, want %+v", p, want)
	}
	if ran := read(t, log); ran != project+"|update --version 0.10.0 --offer\n" || len(a.log) != 0 {
		t.Fatalf("the app's cyfr ran %q, the road took %q", ran, a.log)
	}

	change.OnRelease = true
	standInSelf(t, answer(change))
	if p := offered(); p.Title != "Give each person's programs a computer of their own?" || p.Step != desktop.StepStack {
		t.Fatalf("a CYFR on its release that would first get the devices is offered %+v", p)
	}
	standInSelf(t, answer(shownChange{Current: "This CYFR is on release 0.10.0 already, so there is nothing to update."}))
	if p := offered(); !reflect.DeepEqual(p, desktop.UpdatePlan{Says: []string{"CYFR is up to date."}}) {
		t.Fatalf("a CYFR on its release is offered %+v", p)
	}
	for script, why := range map[string]string{
		"printf '%s\\n' '{\"change\":\"a change\"}'\n": "Its answer could not be read.",
		"printf '%s\\n' 'Error: no upgrade path between them.' \"To keep it, run 'cyfr update --version 0.9.0'.\" >&2\nexit 1\n": "no upgrade path between them.\nTo keep it, run 'cyfr update --version 0.9.0'.",
	} {
		standInSelf(t, script)
		if p := offered(); !reflect.DeepEqual(p, desktop.UpdatePlan{Refused: "CYFR cannot be updated from here. Details says why.", Details: why}) {
			t.Errorf("%q is offered %+v", script, p)
		}
	}
}

// The run a press starts is the app's own cyfr with the plan's arguments, its
// output the record, in a session of its own, so the app's end does not end
// it. A CYFR's names that CYFR's folder; the app's own keeps the environment
// the app has, which the app it opens again then has too.
func TestTheRunStartsApartFromTheAppItsOutputTheRecord(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("the session is read from /proc")
	}
	newAppScenario(t, "0.9.0", "0.10.0", "0.9.0")
	standInSelf(t, "read -r _ _ _ _ _ sid _ < /proc/$$/stat\necho \"session $sid pid $$\"\n")
	dir := t.TempDir()
	record, err := os.CreateTemp(t.TempDir(), "update.log")
	if err != nil {
		t.Fatal(err)
	}
	wait, err := beginWindowUpdate(desktop.UpdatePlan{Dir: dir, Args: []string{"update", "--version", "0.10.0"}}, record)
	record.Close()
	if err != nil || wait() != nil {
		t.Fatalf("the run answered %v", err)
	}
	said := read(t, record.Name())
	if f := strings.Fields(said); len(f) != 4 || f[0] != "session" || f[2] != "pid" || f[1] != f[3] {
		t.Fatalf("the run said %q: not the leader of a session of its own", said)
	}
	t.Setenv(folderVar, "/the/persons/own")
	if record, err = os.Create(record.Name()); err != nil {
		t.Fatal(err)
	}
	wait, err = beginWindowUpdate(desktop.UpdatePlan{Args: []string{"update", "--version", "0.11.0"}}, record)
	record.Close()
	if err != nil || wait() != nil {
		t.Fatalf("the app's run answered %v", err)
	}
	if ran := read(t, filepath.Join(filepath.Dir(must(selfExecutable())), "log")); ran != dir+"|update --version 0.10.0\n/the/persons/own|update --version 0.11.0\n" {
		t.Fatalf("the app's cyfr ran %q", ran)
	}
}

// An update runs while it holds cyfr update's lock.
func TestAnUpdateRunsWhileItHoldsItsLock(t *testing.T) {
	saved := updateLockPath
	t.Cleanup(func() { updateLockPath = saved })
	updateLockPath = filepath.Join(t.TempDir(), "update.lock")
	if windowUpdateRuns("") {
		t.Fatal("an update runs with no lock")
	}
	unlock, err := lockUpdate()
	if err != nil {
		t.Fatal(err)
	}
	if !windowUpdateRuns("") {
		t.Fatal("an update holding its lock does not run")
	}
	unlock()
	if windowUpdateRuns("") {
		t.Fatal("an update runs once its lock is let go")
	}
}

func must(path string, err error) string {
	if err != nil {
		panic(err)
	}
	return path
}

// theRecord makes the update's record in a home of the test's own and
// answers it open for writing, as the run the app starts has it for
// its output.
func theRecord(t *testing.T) *os.File {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	if err := os.MkdirAll(filepath.Dir(windowRecord()), 0o700); err != nil {
		t.Fatal(err)
	}
	f, err := os.OpenFile(windowRecord(), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	return f
}

// The app's own update, whose output is the record, updates the app alone,
// wherever it runs: in a folder that holds a CYFR it calls no Docker, hands
// nothing on, and opens the app again with --updated. The same update at a
// terminal reopens it plainly and goes on to the folder's CYFR.
func TestTheAppsUpdateFromTheAppUpdatesTheAppAlone(t *testing.T) {
	a := newAppScenario(t, "1.0.0", "1.1.0", "1.0.0")
	a.theAppsOwn()
	a.road.ran = true
	record := theRecord(t)
	if err := runUpdate(a.ctx, record, record, updateOptions{version: "1.1.0", again: typedUpdate(updateOptions{version: "1.1.0"})}); err != nil {
		t.Fatalf("cyfr update answered %v:\n%s", err, read(t, record.Name()))
	}
	a.steps("fetch 1.1.0", "elevate cyfr update --version=1.1.0", "quit", "replace installer 1.1.0", "finish", "reopen --updated")
	if said := read(t, record.Name()); !strings.HasSuffix(said, "\nThe CYFR app is release 1.1.0.\n") || !strings.Contains(said, "\n"+desktop.ClosingApp+"\n") {
		t.Fatalf("the update said %q", said)
	}
	if a.handed != nil {
		t.Fatalf("the update went on as %q", a.handed)
	}
	a.untouched()

	b := newAppScenario(t, "1.0.0", "1.1.0", "1.0.0")
	b.theAppsOwn()
	b.road.ran = true
	if _, err := b.run(updateOptions{version: "1.1.0", yes: true}); err != nil || b.log[len(b.log)-1] != "reopen" || b.handed == nil {
		t.Fatalf("at a terminal the app was reopened as %q, the update handed on as %q (%v)", b.log, b.handed, err)
	}
}

// A refusal of the app's own update, run by the app, is one sentence for the
// person and the whole of it in the record before that. One before the app
// closes replaces nothing and closes nothing: a download that fails its
// check among them.
func TestARefusedUpdateOfTheAppSaysOneSentenceAndReplacesNothing(t *testing.T) {
	for name, c := range map[string]struct {
		set   func(a *appScenario)
		steps []string
		whole string
		says  string
	}{
		"its check": {func(a *appScenario) {
			a.road.fetchErr = fmt.Errorf("The CYFR app of release 1.1.0 did not verify (%w)", release.ErrUnverified)
		}, []string{"fetch 1.1.0"}, "did not verify (release not verified)", "The download did not pass its check, so it was not installed."},
		"its download": {func(a *appScenario) {
			a.road.fetchErr = errors.New("cyfr update could not download it (no route to host)")
		},
			[]string{"fetch 1.1.0"}, "no route to host", "The download did not finish. Nothing was changed."},
		"another update": {func(a *appScenario) {
			unlock, err := lockUpdate()
			if err != nil {
				a.t.Fatal(err)
			}
			a.t.Cleanup(unlock)
		}, nil, "Another cyfr update is changing CYFR", "Another update is changing CYFR on this computer. Nothing was changed."},
		"its installer": {func(a *appScenario) { a.road.ran, a.road.replaceErr = true, errors.New("exit status 100") },
			[]string{"fetch 1.1.0", "elevate cyfr update --version=1.1.0", "quit", "replace installer 1.1.0", "go back", "reopen --updated"},
			"exit status 100", "The update did not install. The app is still 1.0.0."},
	} {
		t.Run(name, func(t *testing.T) {
			a := newAppScenario(t, "1.0.0", "1.1.0", "1.0.0")
			a.theAppsOwn()
			c.set(a)
			record := theRecord(t)
			err := runUpdate(a.ctx, record, record, updateOptions{version: "1.1.0", again: typedUpdate(updateOptions{version: "1.1.0"})})
			if err == nil || err.Error() != c.says || !strings.Contains(read(t, record.Name()), c.whole) {
				t.Fatalf("cyfr update answered %v, the record %q", err, read(t, record.Name()))
			}
			a.steps(c.steps...)
			a.untouched()
			if got := machine.appRelease(); got != "1.0.0" {
				t.Fatalf("the app is release %s", got)
			}
		})
	}
}

// The CYFR's own update from the app (--confirmed), and its question,
// touch the CYFR in the folder alone, at this program's release: the app
// and the program are never fetched, closed or replaced, a release other
// than this program's is refused with nothing changed, and the confirmed
// change holds cyfr update's lock, refused while another update holds it.
func TestTheStacksYesNeverTouchesTheApp(t *testing.T) {
	a := newAppScenario(t, "0.10.0", "0.11.0", "0.11.0")
	a.theAppsOwn()
	for _, o := range []updateOptions{{version: "0.10.0", confirmed: "c0ffee"}, {version: "0.10.0", offer: true}} {
		a.manifests = nil
		if _, err := a.run(o); err == nil || !reflect.DeepEqual(a.manifests, []string{"0.10.0"}) || len(a.log) != 0 || len(a.fetched) != 0 {
			t.Fatalf("%+v answered %v, the road took %q, the stack's update was asked %v", o, err, a.log, a.manifests)
		}
	}
	a.manifests = nil
	for _, o := range []updateOptions{{version: "0.11.0", confirmed: "c0ffee"}, {confirmed: "c0ffee"}, {version: "0.11.0", offer: true}} {
		if _, err := a.run(o); err == nil || !strings.HasPrefix(err.Error(), "This cyfr is release 0.10.0, not release "+o.version+", which the CYFR app named; nothing was changed") {
			t.Fatalf("%+v answered %v", o, err)
		}
	}
	a.untouched()
	if len(a.log) != 0 {
		t.Fatalf("the road took %q", a.log)
	}
	unlock, err := lockUpdate()
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if _, err := a.run(updateOptions{version: "0.10.0", confirmed: "c0ffee"}); !errors.Is(err, errUpdateRuns) || len(a.manifests) != 0 {
		t.Fatalf("a confirmed change while another update runs answered %v, the stack's update asked %v", err, a.manifests)
	}
}
