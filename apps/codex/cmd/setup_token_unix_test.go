// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/shell"
)

// setsUp is the app's Set up and start of the folder, and the setup token its
// CYFR then has, a new one's: the home makes it while nobody serves it.
func (p workProject) setsUp() string {
	p.t.Helper()
	p.t.Cleanup(func() { made.home, made.token, made.to = "", "", nil })
	if err := setUpHere(p.t.Context(), shell.NewWork(p.t.Context()), p.project, func(string) {}); err != nil {
		p.t.Fatal(err)
	}
	return madeToken
}

// booted leaves a database in the folder, as a CYFR that has started has.
func (p workProject) booted() {
	p.t.Helper()
	at := filepath.Join(p.project, databaseAt)
	if err := errors.Join(os.MkdirAll(filepath.Dir(at), 0o755), os.WriteFile(at, nil, 0o600)); err != nil {
		p.t.Fatal(err)
	}
}

// The setup token of a CYFR the app sets up comes to the app in the one line
// that ends the run, and is nowhere else: in no step, no argument, no file of
// the folder and no word of Docker's. A run that starts the CYFR again makes
// none, and leaves the first one's to be offered.
func TestTheAppsSetupTokenComesByItsPipeAlone(t *testing.T) {
	p := newWorkProject(t)
	said := recordWorksStdout(t)
	if token := p.setsUp(); made.token != token || made.home == "" {
		t.Fatalf("the app keeps the token %q of the home %q", made.token, made.home)
	}
	lines := strings.Split(strings.TrimSpace(said.String()), "\n")
	for i, line := range lines {
		if last := i == len(lines)-1; strings.Contains(line, madeToken) != last {
			t.Errorf("line %d of %d is %s", i+1, len(lines), line)
		}
	}
	for name, content := range folderOf(t, p.project) {
		if strings.Contains(content, madeToken) {
			t.Errorf("%s holds the setup token", name)
		}
	}
	if log := strings.Join(p.log(), "\n"); strings.Contains(log, madeToken) || !strings.Contains(log, " --log-driver none ") {
		t.Errorf("Docker was told the token, or logs it:\n%s", log)
	}
	home := made.home
	p.booted()
	if err := setUpHere(t.Context(), shell.NewWork(t.Context()), p.project, func(string) {}); err != nil {
		t.Fatal(err)
	}
	if made.token != madeToken || made.home != home {
		t.Errorf("after the CYFR started again the app keeps %q of %q", made.token, made.home)
	}
}

// A CYFR that made its link and then did not start has it all the same, and
// makes no other by itself: the app keeps it for when it runs.
func TestAFailedFirstStartKeepsTheAppsSetupToken(t *testing.T) {
	p := newWorkProject(t)
	t.Cleanup(func() { made.home, made.token, made.to = "", "", nil })
	p.answer("up.exit", "1")
	if err := setUpHere(t.Context(), shell.NewWork(t.Context()), p.project, func(string) {}); err == nil {
		t.Fatal("a CYFR that did not start was set up")
	} else if strings.Contains(err.Error(), madeToken) {
		t.Errorf("the failure says the token: %v", err)
	}
	if made.token != madeToken {
		t.Errorf("the app keeps %q", made.token)
	}
}
