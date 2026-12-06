// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// standInApp makes the installed CYFR app a stand-in at a path of its own
// (runStandIn, as CYFR) that records how it was started, and answers the
// record's file; display is whether this machine has a display.
func standInApp(t *testing.T, display bool) string {
	t.Helper()
	app := filepath.Join(t.TempDir(), "CYFR")
	standInLink(t, app)
	record := filepath.Join(t.TempDir(), "started")
	t.Setenv(fakeRecord, record)
	was, wasDisplay := installedApp, hasDisplay
	installedApp = func() (string, error) { return app, nil }
	hasDisplay = func() bool { return display }
	t.Cleanup(func() { installedApp, hasDisplay = was, wasDisplay })
	return record
}

// cyfr setup starts the installed app with no folder or other argument,
// whichever directory it runs in and whatever CYFR_FOLDER names (the app's
// cyfr reads that itself), says so naming no directory, and returns
// without waiting for it, writing nothing.
func TestSetupOpensTheAppSuggestingNothing(t *testing.T) {
	record := standInApp(t, true)
	ranIn := t.TempDir()
	t.Chdir(ranIn)
	dir := filepath.Join(t.TempDir(), "cyfr")
	t.Setenv(folderVar, dir)
	out, err := runCommand(t, t.Context(), "setup")
	if err != nil {
		t.Fatalf("cyfr setup answered %v\n%s", err, out)
	}
	if want := "Opening the CYFR app.\n"; out != want {
		t.Errorf("cyfr setup printed %q, want %q", out, want)
	}
	var started []byte
	for closes := time.Now().Add(10 * time.Second); ; {
		if started, err = os.ReadFile(record); err == nil && strings.HasSuffix(string(started), "\n") {
			break
		}
		if time.Now().After(closes) {
			t.Fatalf("the app was not started within 10 s (%v)", err)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded wait for a program this test does not hold to write its record
	}
	if got := strings.Fields(string(started)); len(got) != 1 || filepath.Base(got[0]) != "CYFR" {
		t.Errorf("the app was started as %q, want CYFR alone", started)
	}
	if entries, _ := os.ReadDir(ranIn); len(entries) != 0 {
		t.Errorf("cyfr setup wrote %d entries in the directory it ran in, want none", len(entries))
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Errorf("cyfr setup made CYFR's folder (%v)", err)
	}
}

// Without the app installed, or without a display, cyfr setup refuses and
// starts nothing.
func TestSetupRefusesWithoutTheAppOrADisplay(t *testing.T) {
	for _, c := range []struct {
		name    string
		app     bool
		display bool
		want    string
	}{
		{"no app", false, true, "cyfr setup opens the CYFR app, which is not installed here. Run cyfr up at a terminal."},
		{"no app, no display", false, false, "cyfr setup opens the CYFR app, which is not installed here. Run cyfr up at a terminal."},
		{"no display", true, false, "This machine has no display for the CYFR app. Run cyfr up here instead."},
	} {
		t.Run(c.name, func(t *testing.T) {
			record := standInApp(t, c.display)
			if !c.app {
				missing := filepath.Join(t.TempDir(), "CYFR")
				installedApp = func() (string, error) { return missing, nil }
			}
			t.Chdir(t.TempDir())
			out, err := runCommand(t, t.Context(), "setup")
			if err == nil || err.Error() != c.want {
				t.Fatalf("cyfr setup answered %v (%q), want %q", err, out, c.want)
			}
			if _, err := os.Stat(record); !os.IsNotExist(err) {
				t.Errorf("cyfr setup started the app (%v)", err)
			}
		})
	}
}
