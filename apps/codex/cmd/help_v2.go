// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

// groupCommandOrder defines the display order within each help group.
// Every registered command must appear in its group.
var groupCommandOrder = map[string][]string{
	"server": {"setup", "up", "setup-link", "access", "down", "update", "backup", "restore", "uninstall", "apparmor-profile"},
}

// groupWords are the words the help group id says first: none, since this
// cyfr's commands use no word of CYFR's own.
func groupWords(string) []string { return nil }
