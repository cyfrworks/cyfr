// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/desktop"
	"github.com/cyfr/codex/internal/release"
	"github.com/cyfr/codex/internal/shell"
	"github.com/cyfr/codex/internal/version"
)

// The CYFR app's updates (internal/desktop/update.go), worked out and run by
// the app's own cyfr. Each run is cyfr update itself, the same transaction a
// person runs in a terminal. The app's own update and that of this
// computer's own CYFR are two presses: the app's ends with the app opened
// again at the new release, and only that app offers the CYFR's change,
// worked out by the new release's own code (cyfr update --offer) and made
// only as it was asked (--confirmed).

// offerWithin bounds the read of this computer's own CYFR's change: the
// manifest's fetch and the schema's read, each bounded within it.
const offerWithin = composeRunTimeout + 2*time.Minute

// updateRecordName is the record, the output of each run the app starts, in
// the device's folder beside its list of CYFRs; windowRecord is its path.
const updateRecordName = "update.log"

func windowRecord() string {
	dir, err := shell.DeviceFolder()
	if err != nil {
		return ""
	}
	return filepath.Join(dir, updateRecordName)
}

// writesTheRecord is whether out is the record: the run the app started, its
// output that file by its start (beginWindowUpdate). That run is the app's
// alone (updateAppAlone).
func writesTheRecord(out io.Writer) bool {
	f, ok := out.(*os.File)
	if !ok {
		return false
	}
	mine, err := f.Stat()
	if err != nil {
		return false
	}
	record, err := os.Stat(windowRecord())
	return err == nil && os.SameFile(mine, record)
}

// windowLook is the release newer than this app's, ours, whose own cyfr this
// is, "" for none: cyfr update's own choice (updateTarget), which asks GitHub for
// CYFR's published releases and sends nothing of this computer, its account
// or its CYFRs. A development build asks nothing.
func windowLook(ctx context.Context, ours string) (string, error) {
	target, _, _, err := updateTarget(ctx, ours, "", func(string) bool { return true })
	return target, err
}

// windowBehind is whether the CYFR in project has an update to ours: its
// compose file names an earlier release, and it can go on to ours.
func windowBehind(ctx context.Context, ours, project string) bool {
	if !release.IsNewer(ours, folderRelease(project)) {
		return false
	}
	// Where that cannot be told the press says why.
	why, _ := stays(ctx, project, ours)
	return why == ""
}

// stays is why the CYFR in project cannot go on to release target, as this
// app's own cyfr says it (--goes-on), "" where it can or none is set up there.
// It fails where that cannot be told.
func stays(ctx context.Context, project, target string) (string, error) {
	if state, err := folderHolds(project); err != nil || state != folderSetUp {
		return "", err
	}
	self, err := selfExecutable()
	if err != nil {
		return "", err
	}
	c := exec.CommandContext(ctx, self, "update", "--version", target, "--goes-on")
	c.Env = append(os.Environ(), folderVar+"="+project)
	var out, said bytes.Buffer
	c.Stdout, c.Stderr = &out, &said
	if err := runWithin(offerWithin, c); err != nil {
		return "", errors.New(cmp.Or(lastError(said.String()), err.Error()))
	}
	return strings.TrimSpace(out.String()), nil
}

// windowOffer works out a press on the app's control.
func windowOffer(ctx context.Context, step, target, project string) desktop.UpdatePlan {
	if step == desktop.StepStack {
		return stackOffer(ctx, project)
	}
	return appOffer(ctx, target, project)
}

// appOffer is the app's own update to target, refused where this computer's
// own CYFR, in project or, with none open, in CYFR's folder, cannot go on to
// target or that cannot be told (stays), as cyfr update refuses it. What the
// transaction would refuse before it closes the app is asked next, as its run,
// which has no terminal, would meet it (the road's elevation, asking nothing):
// refused, the person is given the command to run in a terminal, or, where
// their account may not run it either, told so. Where the app's files are
// target already the run only closes the app and opens it again
// (installedRoad), as any account may.
func appOffer(ctx context.Context, target, project string) desktop.UpdatePlan {
	run := desktop.UpdatePlan{Step: desktop.StepApp, Target: target, Args: []string{"update", "--version", target}}
	if machine.appRelease() == target {
		return run
	}
	cask := caskInstalled()
	road := appRoadHere()
	if cask {
		road = caskRoad{exact: true}
	}
	if road == nil {
		return desktop.UpdatePlan{Refused: "This system has no installer to update the app with."}
	}
	if project == "" {
		var err error
		if project, err = cyfrFolder(); err != nil {
			return desktop.UpdatePlan{Refused: err.Error()}
		}
	}
	switch why, err := stays(ctx, project, target); {
	case err != nil:
		return desktop.UpdatePlan{Refused: "The app stays: whether the CYFR on this computer can go on to " + target + " could not be told. Details says why.", Details: err.Error()}
	case why != "":
		return desktop.UpdatePlan{Refused: "The app stays: the CYFR on this computer cannot go on to " + target + ". Details says why.", Details: why}
	}
	var said strings.Builder
	let, err := road.elevate(&said, appUpdateCommand(target), false)
	if err != nil {
		return byHand(target, said.String(), err)
	}
	let()
	return run
}

// appUpdateCommand is the command that updates the app to target at a
// terminal, as a shell reads it.
func appUpdateCommand(target string) string {
	return commandSaid([]string{"update", "--version", target})
}

// byHand is what the person does where the road's elevation refused the
// app's update to target with err, having said what: the command to run in a
// terminal, or, where their account may not run it there either, whom to ask.
func byHand(target, said string, err error) desktop.UpdatePlan {
	// On a Mac only an account that may not write the app is refused, which
	// sudo lets write it (macRoad's elevate).
	if machine.system() == "darwin" {
		return desktop.UpdatePlan{Says: []string{"This account may not change the app. Run this in a terminal:"}, Terminal: "sudo " + appUpdateCommand(target)}
	}
	if _, administers, asked := administrator(); asked == nil && !administers {
		return desktop.UpdatePlan{Refused: "Only an administrator of this computer can update the app.", Details: said + err.Error()}
	}
	return desktop.UpdatePlan{Says: []string{"This computer needs your password to update the app. Run this in a terminal:"}, Terminal: appUpdateCommand(target)}
}

// stackOffer is the change of this computer's own CYFR in project, as this
// release's own cyfr update works it out (--offer): the question to ask,
// with the whole change as its details.
func stackOffer(ctx context.Context, project string) desktop.UpdatePlan {
	refused := func(why string) desktop.UpdatePlan {
		return desktop.UpdatePlan{Refused: "CYFR cannot be updated from here. Details says why.", Details: why}
	}
	self, err := selfExecutable()
	if err != nil {
		return refused(err.Error())
	}
	c := exec.CommandContext(ctx, self, "update", "--version", version.Version, "--offer")
	c.Env = append(os.Environ(), folderVar+"="+project)
	var out, said bytes.Buffer
	c.Stdout, c.Stderr = &out, &said
	if err := runWithin(offerWithin, c); err != nil {
		return refused(cmp.Or(lastError(said.String()), err.Error()))
	}
	text := strings.TrimSuffix(out.String(), "\n")
	var shown shownChange
	if err := json.Unmarshal([]byte(text[strings.LastIndex(text, "\n")+1:]), &shown); err != nil ||
		(shown.Change == "" || shown.Confirmation == "") && shown.Current == "" {
		return refused("Its answer could not be read.")
	}
	if shown.Current != "" {
		return desktop.UpdatePlan{Says: []string{"CYFR is up to date."}}
	}
	title := "Update CYFR to " + version.Version + "?"
	if shown.OnRelease {
		title = "Give each person's programs a computer of their own?"
	}
	return desktop.UpdatePlan{Step: desktop.StepStack, Title: title, Says: shown.Says, Details: strings.TrimSpace(shown.Change), Dir: project,
		Args: []string{"update", "--version", version.Version, "--confirmed", shown.Confirmation}}
}

// updateAppAlone is the app's own update to o.version as the app started it,
// its output the record. It is a road of its own: it changes the app and
// nothing else, whatever it finds, so no press on the app's update reaches a
// CYFR. A refusal ends the record, before the lock is let go, whole and then
// in the lines the app reads (desktop.RefusalLines).
func updateAppAlone(ctx context.Context, out io.Writer, o updateOptions) error {
	unlock, err := lockUpdate()
	if err == nil {
		defer unlock()
		err = replaceApp(ctx, out, o)
	}
	if err == nil {
		return nil
	}
	why, command := windowRefusal(err, o.version)
	fmt.Fprintf(out, "%v\n%s", err, desktop.RefusalLines(why, command))
	return handedOver{exitFailure}
}

func replaceApp(ctx context.Context, out io.Writer, o updateOptions) error {
	if !release.IsVersion(o.version) {
		return fmt.Errorf("%q is not a release version; nothing was changed", o.version)
	}
	road := appRoadHere()
	if caskInstalled() {
		road = caskRoad{exact: true}
	}
	app := machine.appRelease()
	if app == o.version {
		road = installedRoad{road}
	}
	return updateApp(ctx, out, road, app, o.version, o.again)
}

// installedRoad is the road of an app whose files are the release asked for
// already while the app before them still runs, as an installer run by hand
// or another account's update leaves it: nothing is fetched or replaced, so
// the app is closed and opened again.
type installedRoad struct{ appRoad }

func (installedRoad) fetch(context.Context, io.Writer, string, string) (*staged, error) {
	return &staged{}, nil
}
func (installedRoad) elevate(io.Writer, string, bool) (func(), error) { return func() {}, nil }
func (installedRoad) replace(_ io.Writer, _ *staged, _ bool, closeApp func() error) error {
	return closeApp()
}
func (installedRoad) finish(io.Writer, *staged, bool) error { return nil }
func (installedRoad) restartsTheBox() []string              { return nil }

// windowRefusal is why the app's own update to target was refused with err,
// in one sentence for the person, and the command they have to run instead
// where there is one. Past the download it reads which release the app is
// now.
func windowRefusal(err error, target string) (why, command string) {
	var unfetched notFetched
	var unelevated notElevated
	switch {
	case errors.Is(err, errUpdateRuns):
		return "Another update is changing CYFR on this computer. Nothing was changed.", ""
	case errors.Is(err, release.ErrUnverified):
		return "The download did not pass its check, so it was not installed.", ""
	case errors.As(err, &unfetched):
		return "The download did not finish. Nothing was changed.", ""
	case errors.As(err, &unelevated):
		hand := byHand(target, "", unelevated)
		return hand.Refused + strings.Join(hand.Says, " "), hand.Terminal
	case errors.Is(err, errInstallerHeld):
		return "Another program on this computer is installing software. Try again once it has finished.", ""
	}
	switch app := machine.appRelease(); app {
	case target:
		return "The update is installed, but the app could not be closed or opened again.", ""
	case "":
		return "The update did not install, and which release the app is now could not be read.", ""
	default:
		return "The update did not install. The app is still " + app + ".", ""
	}
}

// lastError is what cyfr ended on: its last "Error: " line and every line
// after it, since a refusal may say what to do on lines of its own.
func lastError(said string) string {
	var last []string
	for _, line := range strings.Split(strings.TrimSpace(said), "\n") {
		line = strings.TrimSpace(line)
		if s, ok := strings.CutPrefix(line, "Error: "); ok {
			last = []string{s}
		} else if last != nil {
			last = append(last, line)
		}
	}
	return strings.Join(last, "\n")
}

// beginWindowUpdate starts plan's run, the app's own cyfr, for a CYFR's its
// folder named as CYFR's (folderVar), apart from this cyfr and the app
// (detachedFromApp): the app's update closes the app, and with it this cyfr,
// and goes on to open it again, in the environment this one has. Its output
// is record, a file, never a pipe of the app's, which would end it
// once nobody read it. Its input is nothing: no question is asked.
func beginWindowUpdate(p desktop.UpdatePlan, record *os.File) (func() error, error) {
	self, err := selfExecutable()
	if err != nil {
		return nil, fmt.Errorf("The app's cyfr could not be found (%v); nothing was changed", err)
	}
	c := exec.Command(self, p.Args...)
	c.Env, c.Stdout, c.Stderr = os.Environ(), record, record
	if p.Dir != "" {
		c.Env = append(c.Env, folderVar+"="+p.Dir)
	}
	c.SysProcAttr = detachedFromApp()
	if err := c.Start(); err != nil {
		return nil, fmt.Errorf("The update could not be started apart from this app (%v); nothing was changed. Run 'cyfr update' in a terminal instead", err)
	}
	return c.Wait, nil
}

// windowUpdateRuns is whether an update runs on this computer, by the
// locks it holds: cyfr update's own while it changes the app or this
// program, and the stack's of the CYFR in project while that one's runs.
func windowUpdateRuns(project string) bool {
	if f, err := os.Open(updateLockPath); err == nil {
		held, _ := takeLock(f)
		f.Close()
		if held {
			return true
		}
	}
	return project != "" && access.Locked(project)
}
