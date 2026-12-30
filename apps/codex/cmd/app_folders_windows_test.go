// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build windows

package cmd

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The folders of this account's programs and of their settings are the ones
// Windows answers, in the profile folder USERPROFILE names (this test binary's
// own home): LOCALAPPDATA and APPDATA, set to another folder or taken away,
// move neither. So no test of this package reaches the account of whoever runs
// it, and none of what is installed is missed.
func TestWindowsAnswersTheAccountsFolders(t *testing.T) {
	profile := os.Getenv("USERPROFILE")
	for variable, folder := range map[string]func() (string, error){"LOCALAPPDATA": programsFolder, "APPDATA": configFolder} {
		want, err := folder()
		if err != nil || !strings.HasPrefix(strings.ToLower(want), strings.ToLower(profile)+`\`) {
			t.Fatalf("the folder is %q (%v), not in the profile folder %q", want, err, profile)
		}
		for _, elsewhere := range []string{filepath.Join(t.TempDir(), "elsewhere"), ""} {
			t.Setenv(variable, elsewhere)
			if got, err := folder(); err != nil || got != want {
				t.Errorf("with %s=%q the folder is %q (%v), want %q", variable, elsewhere, got, err, want)
			}
		}
	}
}
