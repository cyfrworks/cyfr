// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows && !darwin

package cmd

import (
	"os"
	"path/filepath"
	"testing"
)

// The account's own data is where the app looks for it: XDG_DATA_HOME, where
// that is a whole path, and else the folder every desktop takes without it.
func TestTheAccountsDataIsWhereTheAppLooks(t *testing.T) {
	home, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	own, usual := t.TempDir(), filepath.Join(home, ".local", "share")
	for told, want := range map[string]string{"": usual, "not/whole": usual, own: own} {
		t.Setenv("XDG_DATA_HOME", told)
		if got, err := localData(); err != nil || got != want {
			t.Errorf("with XDG_DATA_HOME=%q the folder is %q (%v), want %q", told, got, err, want)
		}
	}
}
