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

// The folder of this account's own data is the one Windows answers, in the
// profile folder USERPROFILE names (this test binary's own home): LOCALAPPDATA,
// set to another folder or taken away, does not move it. So no test of this
// package reaches the account of whoever runs it, and none of what is installed
// is missed.
func TestWindowsAnswersTheAccountsFolder(t *testing.T) {
	profile := os.Getenv("USERPROFILE")
	want, err := localData()
	if err != nil || !strings.HasPrefix(strings.ToLower(want), strings.ToLower(profile)+`\`) {
		t.Fatalf("the folder is %q (%v), not in the profile folder %q", want, err, profile)
	}
	for _, elsewhere := range []string{filepath.Join(t.TempDir(), "elsewhere"), ""} {
		t.Setenv("LOCALAPPDATA", elsewhere)
		if got, err := localData(); err != nil || got != want {
			t.Errorf("with LOCALAPPDATA=%q the folder is %q (%v), want %q", elsewhere, got, err, want)
		}
	}
}
