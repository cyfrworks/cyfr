// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package cmd

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The DEB's road installs the verified copy through apt as one root
// command bounded by appReplaceWithin, waiting for another installer that
// holds the package lock, reinstalling a release dpkg left part way and
// allowing an older release only where --version asks for one. The app is
// closed once apt is done, and not where it failed.
func TestTheDebRoadInstallsThroughApt(t *testing.T) {
	for _, c := range []struct {
		older bool
		apt   string
	}{
		{false, "apt-get install -y -o DPkg::Lock::Timeout=900 --reinstall \"$d/cyfr-desktop.deb\""},
		{true, "apt-get install -y -o DPkg::Lock::Timeout=900 --reinstall --allow-downgrades \"$d/cyfr-desktop.deb\""},
	} {
		m := standInMachine(t)
		var out bytes.Buffer
		closed := 0
		closeApp := func() error {
			if closed++; len(m.applied) != 1 {
				t.Error("the app was closed before apt installed the new one")
			}
			return nil
		}
		if err := (debRoad{}).replace(&out, &staged{file: "/tmp/cyfr-update-1/the.deb", sum: "abc"}, c.older, closeApp); err != nil || closed != 1 {
			t.Fatalf("the road answered %v, the app closed %d times", err, closed)
		}
		if len(m.applied) != 1 || len(m.applied[0]) != 1 {
			t.Fatalf("the road ran as root %q, want one command", m.applied)
		}
		ran := m.applied[0][0]
		account, _ := user.Current()
		if !strings.HasPrefix(ran, "'systemd-run' '--wait' '--pipe' '--collect' '--quiet' '--setenv=LC_ALL=C' '-p' 'RuntimeMaxSec=1200' '-p' 'KillSignal=SIGKILL' '-p' 'TimeoutStopSec=10' '--' '/bin/sh' '-c' '( ") || !strings.Contains(ran, c.apt) ||
			!strings.Contains(ran, "runuser -u '\\''"+account.Username+"'\\'' -- cat -- '\\''/tmp/cyfr-update-1/the.deb'\\''") || !strings.Contains(ran, "sha256sum --check --strict --quiet") {
			t.Errorf("the road ran as root %q, want the bounded check and %q", ran, c.apt)
		}
	}
}

// A refusal of apt says what apt answered.
func TestTheDebRoadSaysWhatItsInstallerAnswered(t *testing.T) {
	m := standInMachine(t)
	m.applyErr = exec.Command("/bin/sh", "-c", "exit 100").Run()
	err := (debRoad{}).replace(&bytes.Buffer{}, &staged{file: "f", sum: "s"}, false, func() error {
		t.Error("the app was closed for an install that failed")
		return nil
	})
	if err == nil || err.Error() != "apt could not install the CYFR app's package (exit status 100)" || errors.Is(err, errOverran) {
		t.Errorf("apt's refusal answered %v", err)
	}
}

// An install apt gave up, since another program held its lock for the whole of
// apt's wait, is told in the same words whichever way root is reached: the app
// is as it was, and Try again is the way on.
func TestTheDebRoadTellsOfAnotherInstallerHoldingTheLock(t *testing.T) {
	standInMachine(t)
	machine.apply = func(out io.Writer, _ []string) error {
		fmt.Fprintln(out, "E: Unable to acquire the dpkg frontend lock (/var/lib/dpkg/lock-frontend), "+aptGaveUp)
		return errors.New("exit status 100")
	}
	var said bytes.Buffer
	err := (debRoad{}).replace(&said, &staged{file: "f", sum: "s"}, false, func() error {
		t.Error("the app was closed for an install that failed")
		return nil
	})
	why, _ := windowRefusal(err, "1.1.0")
	if want := "Another program on this computer is installing software. Try again once it has finished."; why != want {
		t.Errorf("the app says %q, want %q (%v)", why, want, err)
	}
	if !strings.Contains(said.String(), "dpkg frontend lock") {
		t.Errorf("the record holds %q, want what apt said", said.String())
	}
}

// The root command's bound ends what root started, a child that ignores
// SIGTERM among them, before applyWithin answers errOverran: nothing of
// it finishes its work afterwards. Run as a transient unit of this
// account's own systemd where it runs one, else of the system's through a
// sudo that asks for no password, the way root runs it.
func TestApplyWithinEndsWhatRootStartedAtItsBound(t *testing.T) {
	run := func(command string) *exec.Cmd { return nil }
	switch {
	case exec.Command("systemd-run", "--user", "--wait", "--quiet", "--collect", "/bin/true").Run() == nil:
		run = func(command string) *exec.Cmd {
			return exec.Command("/bin/sh", "-c", strings.Replace(command, "'systemd-run' ", "'systemd-run' '--user' ", 1))
		}
	case exec.Command("sudo", "-n", "systemd-run", "--wait", "--quiet", "--collect", "/bin/true").Run() == nil:
		run = func(command string) *exec.Cmd { return exec.Command("sudo", "-n", "/bin/sh", "-c", command) }
	default:
		t.Skip("no systemd here runs a transient unit for this account, nor a sudo without a password for the system's")
	}
	marker := filepath.Join(t.TempDir(), "finished")
	saved := machine.apply
	t.Cleanup(func() { machine.apply = saved })
	machine.apply = func(out io.Writer, commands []string) error {
		c := run(commands[0])
		c.Stdout, c.Stderr = out, out
		return c.Run()
	}
	start := time.Now()
	err := applyWithin(os.Stderr, time.Second, []string{"(trap '' TERM; /bin/sleep 3; printf finished > " + shellQuote([]string{marker}) + ") & wait"})
	if !errors.Is(err, errOverran) {
		t.Fatalf("applyWithin answered %v, want errOverran", err)
	}
	took := time.Since(start)
	time.Sleep(4 * time.Second) // sleep-ok: longer than the child's own work, which a bound that ended it never finishes
	if _, err := os.Stat(marker); err == nil {
		t.Errorf("a child root started finished its work after the bound answered (in %v)", took)
	}
}

// The road's elevation refuses an account that may not administer the
// machine and a refused password before anything else runs, saying that
// CYFR runs as it did; a login it took is forgotten when the update ends.
func TestTheDebRoadElevatesBeforeAnythingCloses(t *testing.T) {
	m := standInMachine(t)
	m.administrator = nil
	var out bytes.Buffer
	if _, err := (debRoad{}).elevate(&out, "cyfr update", true); err == nil || !strings.Contains(err.Error(), "Nothing was changed. Run `cyfr update` again once they have") {
		t.Errorf("an account outside sudo's groups answered %v", err)
	}
	m = standInMachine(t)
	m.authErr = errors.New("no")
	if _, err := (debRoad{}).elevate(&out, "cyfr update", true); err == nil || err.Error() != "The password was not accepted, so nothing was changed and CYFR runs as it did. Run 'cyfr update' again to try again" {
		t.Errorf("a refused password answered %v", err)
	}
	m = standInMachine(t)
	let, err := (debRoad{}).elevate(&out, "cyfr update", true)
	if err != nil || m.authenticated != 1 || m.forgotten != 0 {
		t.Fatalf("the elevation answered %v, authenticated %d, forgot %d", err, m.authenticated, m.forgotten)
	}
	let()
	if m.forgotten != 1 || len(m.applied) != 0 {
		t.Errorf("the login was forgotten %d times, root ran %q", m.forgotten, m.applied)
	}
}

// The app asks the road as its run, which has no terminal,
// meets it: where sudo would ask for a password the road refuses with the
// line to run at a terminal, asking nothing, even where this cyfr has a
// terminal.
func TestTheDebRoadAsksNothingForTheAppsPage(t *testing.T) {
	m := standInMachine(t)
	m.passwordless = false
	var out bytes.Buffer
	if _, err := (debRoad{}).elevate(&out, "cyfr update --version 0.10.0", false); err == nil ||
		err.Error() != "sudo needs your password and there is no terminal for it to ask at, so nothing was changed. Run `cyfr update --version 0.10.0` at a terminal" {
		t.Fatalf("the road answered %v", err)
	}
	if m.authenticated != 0 || out.Len() != 0 {
		t.Fatalf("the road asked for a password %d times and said %q", m.authenticated, out.String())
	}
	// A login sudo holds now: one check, which takes and lets go of
	// nothing, so the run the page offers finds it still there.
	asked := 0
	machine.passwordless = func() bool { asked++; return true }
	let, err := (debRoad{}).elevate(&out, "cyfr update --version 0.10.0", false)
	if err != nil || m.authenticated != 0 || asked != 1 {
		t.Fatalf("with sudo asking nothing the road answered %v, asked for a password %d times, sudo %d times", err, m.authenticated, asked)
	}
	let()
	if m.forgotten != 0 {
		t.Fatalf("the page's check forgot sudo's login %d times", m.forgotten)
	}
}

// A press on Update app leaves a login sudo holds where it is: the run it
// starts is not refused for the press's own check.
func TestAPressOnUpdateAppLeavesSudosLoginAlone(t *testing.T) {
	newAppScenario(t, "1.0.0", "1.1.0", "1.0.0")
	t.Setenv(folderVar, t.TempDir()) // no CYFR here to ask
	appRoadHere = func() appRoad { return debRoad{} }
	held := true
	machine.passwordless = func() bool { return held }
	machine.forget = func() { held = false }
	if p := windowOffer(context.Background(), "app", "1.1.0", ""); p.Step != "app" || !held {
		t.Fatalf("offered %+v, sudo's login held %v", p, held)
	}
}
