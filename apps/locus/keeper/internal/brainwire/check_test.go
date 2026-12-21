// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"os"
	"path/filepath"
	"testing"
)

// A check of a program that is gone, or cannot be run, says so of the
// program beside its words.
func TestACheckOfAProgramThatIsNotThereSaysHowItStands(t *testing.T) {
	home := scratchHome(t)
	p := program("standin", "", nil, [3]int{1, 0, 0})
	if got := serveLive(t, p, []string{"standin"}, home).ask(`{"t":"check","id":"k1"}`); got["program"] != "missing" || got["reason"] != "Stand-in is not installed." {
		t.Fatalf("a missing program: %v", got)
	}
	putScript(t, home, "exit 1")
	if err := os.Chmod(filepath.Join(home, ".local", "bin", "standin"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := serveLive(t, p, []string{"standin"}, home).ask(`{"t":"check","id":"k2"}`); got["program"] != "blocked" || got["reason"] != "Stand-in is in its folder and cannot be run." {
		t.Fatalf("a program that cannot be run: %v", got)
	}
}
