// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"context"
	"errors"
	"io"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// selinuxOn makes the machine's Docker one with selinux-enabled on until t
// ends, and answers how often it was asked.
func selinuxOn(t *testing.T) *int {
	t.Helper()
	asked, saved := new(int), machine
	t.Cleanup(func() { machine = saved })
	machine.selinux = func(context.Context) (bool, error) { *asked++; return true, nil }
	return asked
}

// refusedForSELinux fails unless err says of command which setting stops CYFR,
// where it is set, what to do and that SELinux itself may stay.
func refusedForSELinux(t *testing.T, err error, command string) {
	t.Helper()
	if err == nil {
		t.Fatal("it was not refused")
	}
	for _, want := range []string{
		"CYFR does not run in this Docker, because Docker's own setting selinux-enabled is on. Nothing was changed.",
		"SELinux itself may stay enforcing",
		"Fedora's own Docker (moby-engine)", "sudo systemctl edit --full docker.service", "--selinux-enabled",
		"/etc/docker/daemon.json", "sudo systemctl restart docker", "`" + command + "` again",
	} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal does not say %q:\n%v", want, err)
		}
	}
}

// Every command that starts or changes the stack refuses a Docker with
// selinux-enabled before it asks Docker for anything of the stack or writes; one
// that starts nothing never asks.
func TestADockerWithSELinuxEnabledIsRefusedBeforeAnythingIsChanged(t *testing.T) {
	for _, c := range dockerCommands {
		if c.args[0] == "restore" { // TestARestoreIsRefusedInADockerWithSELinuxEnabled
			continue
		}
		t.Run(strings.Join(c.args, " "), func(t *testing.T) {
			s := standInMachine(t)
			s.reachable = true
			asked := selinuxOn(t)
			dir := cyfrHere(t)
			env := "CYFR_BROWSER=none\n"
			if err := os.WriteFile(".env", []byte(env), 0o600); err != nil {
				t.Fatal(err)
			}
			err := runCommandLine(t, c.args...)
			starts := c.args[0] == "update" || slices.Contains(startingCommands, c.args[0]) && !slices.Equal(c.args, []string{"access", "status"})
			if !starts {
				if *asked != 0 || err != nil && strings.Contains(err.Error(), "selinux") {
					t.Fatalf("it asked %d times and answered %v", *asked, err)
				}
				return
			}
			refusedForSELinux(t, err, commandSaid(inFolder(dir, c.again)))
			if got := read(t, ".env"); got != env {
				t.Errorf(".env is %q, want %q", got, env)
			}
			nothingWritten(t, ".env", "docker-compose.yml")
		})
	}
}

// So does a first run, which makes no folder.
func TestAFirstRunIsRefusedInADockerWithSELinuxEnabled(t *testing.T) {
	s := newFirstRunScenario(t)
	selinuxOn(t)
	dir := filepath.Join(t.TempDir(), "cyfr")
	err := firstRun(t.Context(), dir, initOptions{continuation: continued(upCmd, nil)}, io.Discard, io.Discard)
	refusedForSELinux(t, err, "cyfr up")
	if _, err := os.Lstat(dir); !errors.Is(err, fs.ErrNotExist) || len(s.dockerLog()) != 0 || s.hasCall("ENGINE start") {
		t.Errorf("the refused first run made its folder (%v) or reached Docker: %v", err, s.log())
	}
}

// And a restore, before it stops or puts back anything.
func TestARestoreIsRefusedInADockerWithSELinuxEnabled(t *testing.T) {
	r := newRestoreScenario(t, shippedCompose(t), nil, nil)
	selinuxOn(t)
	before, called := r.held(), len(r.log())
	err := runRestore(t.Context(), r.dir, true, io.Discard, io.Discard)
	refusedForSELinux(t, err, "cyfr restore "+shellQuote([]string{r.dir}))
	if !maps.Equal(before, r.held()) || len(r.log()) != called {
		t.Errorf("the refused restore changed the folder or reached Docker: %v", r.log()[called:])
	}
}

// A Docker that does not say is no refusal: the command asks it next, and says
// what it answers.
func TestADockerThatDoesNotSayIsNotRefused(t *testing.T) {
	saved := machine
	t.Cleanup(func() { machine = saved })
	machine.selinux = func(context.Context) (bool, error) { return true, errors.New("docker info gave no answer") }
	if err := refuseSELinux(t.Context(), "cyfr up"); err != nil {
		t.Error(err)
	}
}
