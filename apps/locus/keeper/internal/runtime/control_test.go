// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package runtime

import (
	"go/build"
	"slices"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
)

// The shipped binary has no trace of the test build's control: its
// listener answers the control's paths as it answers any unknown path, and
// nothing of the control, the direct launcher or the role's runner flag is
// among the files an untagged build compiles.
func TestTheShippedBuildHasNoTestControl(t *testing.T) {
	if testControls != nil {
		t.Fatal("the untagged build has a test control")
	}
	addr, _ := bareListener(t, runtimetest.NewServiceKey(t, testService).Hex, &reportKeeper{asked: make(chan protocol.Request, 1)})
	for _, path := range []string{"/locus/test/v1/runners", "/locus/test/v1/retire_busy", "/locus/test/v1/await_reports", "/locus/test/v1/signal"} {
		a := postTo(t, addr, path)
		if a.status != 404 || a.body != `{"v":4,"error":"not_found"}` || !a.close {
			t.Errorf("%s was answered %+v", path, a)
		}
	}
	for dir, tagged := range map[string][]string{
		".":        {"control_directlaunch.go", "directlaunch.go", "pool_directlaunch.go"},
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
