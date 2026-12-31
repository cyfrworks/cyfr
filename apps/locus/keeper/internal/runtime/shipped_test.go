// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package runtime

import (
	"go/build"
	"slices"
	"testing"
)

// The shipped binary has no trace of the test build: nothing of the direct
// launcher, its pool's readings or the role's flags is among the files an
// untagged build compiles.
func TestTheShippedBuildHasNothingOfTheTestBuilds(t *testing.T) {
	for dir, tagged := range map[string][]string{
		".":        {"directlaunch.go", "pool_directlaunch.go"},
		"../role/": {"keeper_directlaunch.go"},
	} {
		pkg, err := build.Default.ImportDir(dir, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, file := range tagged {
			if slices.Contains(pkg.GoFiles, file) || !slices.Contains(pkg.IgnoredGoFiles, file) {
				t.Errorf("%s%s is compiled into the untagged binary", dir, file)
			}
		}
	}
}
