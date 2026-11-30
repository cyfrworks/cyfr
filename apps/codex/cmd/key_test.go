// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"strings"
	"testing"

	"github.com/cyfr/codex/internal/ops"
)

// cyfr key create's help names the permissions a key may hold and the
// ones a key made without --scope holds as Sanctum.ApiKey does, from the
// catalog ops.gen.cli renders (its --check fails when Sanctum changes and
// the catalog does not follow).
func TestKeyCreateHelpNamesSanctumsPermissions(t *testing.T) {
	usage := keyCreateCmd.Flags().Lookup("scope").Usage
	var names []string
	for _, p := range ops.KeyPermissions {
		names = append(names, p[0])
	}
	if want := "What the key may do (" + strings.Join(names, ", ") + ")"; usage != want {
		t.Errorf("--scope says %q, want %q", usage, want)
	}
	if want := "(" + strings.Join(ops.KeyDefaultPermissions, ", ") + ")"; !strings.Contains(keyCreateCmd.Long, want) {
		t.Errorf("cyfr key create --help does not name the default permissions %s:\n%s", want, keyCreateCmd.Long)
	}
}
