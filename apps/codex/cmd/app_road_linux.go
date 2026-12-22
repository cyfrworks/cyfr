// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package cmd

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os/user"
	"strconv"
	"time"

	"github.com/cyfr/codex/internal/desktop"
)

// systemAppRoad is Linux's: the system's package tool installs the
// release's verified DEB, through the app's update service where it takes
// the update, else through sudo (serviceRoad).
func systemAppRoad() appRoad { return &serviceRoad{} }

// debRoad updates the cyfr-desktop package: apt installs the release's
// DEB once root has checked its copy against the signed sum (stageApp), as
// one root command bounded by appReplaceWithin. dpkg puts back the files
// of an install that fails while it unpacks; one ended part way leaves
// dpkg interrupted, and apt refuses every install, saying so, until an
// administrator runs dpkg --configure -a (the README's update section).
type debRoad struct{}

func (debRoad) fetch(ctx context.Context, out io.Writer, _, target string) (*staged, error) {
	return fetchInstaller(ctx, out, target, "linux", machine.arch())
}

// elevate takes sudo's login, refusing an account that may not
// administer this machine before anything asks (mayAdminister,
// unlockSudo); the login is forgotten once the update is done. Not
// asking, it is one check that sudo would ask nothing, which takes and
// lets go of nothing: the run's own elevation does that.
func (debRoad) elevate(out io.Writer, again string, ask bool) (func(), error) {
	if err := mayAdminister(rootLine([]string{"apt-get install -y ./" + appPackage + "_RELEASE.deb"}, false), out, again); err != nil {
		return nil, err
	}
	if !ask {
		if !machine.passwordless() {
			return nil, sudoNeedsATerminal(again)
		}
		return func() {}, nil
	}
	if err := unlockSudo(out, again); err != nil {
		var refused passwordRefused
		if errors.As(err, &refused) {
			return nil, fmt.Errorf("The password was not accepted, so nothing was changed and CYFR runs as it did. Run '%s' again to try again", again)
		}
		return nil, err
	}
	return machine.forget, nil
}

// aptLockWait is how long apt waits for another program that installs
// software on this machine, its own unattended upgrade say, shorter than
// appReplaceWithin so that apt ends the wait itself and says why; apt says
// whose lock it waits for meanwhile.
const aptLockWait = 15 * time.Minute

// installingWithApt is what the DEB's roads say as apt installs it.
const installingWithApt = desktop.InstallingApp + "'s package with apt..."

// aptWaits is apt-get's option for aptLockWait.
var aptWaits = "DPkg::Lock::Timeout=" + strconv.Itoa(int(aptLockWait.Seconds()))

// replace closes the app once apt has installed the package: the app before
// runs on from the files it has open, so it is gone only for its restart.
func (debRoad) replace(out io.Writer, s *staged, older bool, closeApp func() error) error {
	options := []string{"-o", aptWaits, "--reinstall"}
	if older {
		options = append(options, "--allow-downgrades")
	}
	fmt.Fprintln(out, installingWithApt)
	account, err := user.Current()
	if err != nil {
		return fmt.Errorf("cyfr update could not tell which account runs it (%v); nothing was replaced", err)
	}
	said := &aptSaid{out: out}
	if err := applyWithin(said, appReplaceWithin, []string{stageApp(s.file, s.sum, account.Username, options...)}); err != nil {
		err = fmt.Errorf("apt could not install the CYFR app's package (%w)", err)
		if said.held() {
			return fmt.Errorf("%w: %w", err, errInstallerHeld)
		}
		return err
	}
	return closeApp()
}

// finish keeps nothing: dpkg's own transaction is the package's going back.
func (debRoad) finish(io.Writer, *staged, bool) error { return nil }

func (debRoad) restartsTheBox() []string { return []string{"systemctl restart cyfr-screen"} }
