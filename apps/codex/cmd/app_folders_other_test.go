// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows && !darwin

package cmd

import (
	"os"
	"path/filepath"
	"testing"
)

// The account's own data and cache are where the app looks for them: the folder
// a variable names, where that is a whole path, and else the one every desktop
// takes without it.
func TestTheAccountsFoldersAreWhereTheAppLooks(t *testing.T) {
	home, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	for variable, c := range map[string]struct {
		usual  string
		folder func() (string, error)
	}{
		"XDG_DATA_HOME":  {filepath.Join(home, ".local", "share"), localData},
		"XDG_CACHE_HOME": {filepath.Join(home, ".cache"), localCache},
	} {
		own := t.TempDir()
		for told, want := range map[string]string{"": c.usual, "not/whole": c.usual, own: own} {
			t.Setenv(variable, told)
			if got, err := c.folder(); err != nil || got != want {
				t.Errorf("with %s=%q the folder is %q (%v), want %q", variable, told, got, err, want)
			}
		}
	}
}
