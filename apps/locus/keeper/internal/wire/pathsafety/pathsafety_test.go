// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package pathsafety

import (
	"testing"

	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

type pathCase struct {
	Path    string  `json:"path"`
	Refusal *string `json:"refusal" wire:"null,required"`
}

func paths(t *testing.T) []pathCase {
	t.Helper()
	var v struct {
		Paths []pathCase `json:"paths"`
	}
	wiretest.Load(t, "locus_builds.json", &v)
	if len(v.Paths) == 0 {
		t.Fatal("no paths")
	}
	return v.Paths
}

func refusalOf(c pathCase) Refusal {
	if c.Refusal == nil {
		return ""
	}
	return Refusal(*c.Refusal)
}

// Every path is safe or refused as Prima.PathSafety refuses it, by
// contracts/vectors/locus_builds.json.
func TestEveryPathIsRefusedAsPrimaRefusesIt(t *testing.T) {
	for _, c := range paths(t) {
		if got, want := RelativePath(c.Path), refusalOf(c); got != want {
			t.Errorf("%+q: %q; the vector's %q", c.Path, got, want)
		}
	}
}

// Prima's pattern ends with PCRE's $, which matches before one final
// newline and not before two, so ".." and one newline traverses and ".."
// and two does not; the vector holds both.
func TestDotsBeforeAFinalNewlineTraverse(t *testing.T) {
	want := map[string]Refusal{"..\n": EncodedDots, "a/..\n": EncodedDots, "..\n\n": ""}
	held := map[string]bool{}
	for _, c := range paths(t) {
		if r, ok := want[c.Path]; ok {
			held[c.Path] = true
			if refusalOf(c) != r {
				t.Errorf("the vector refuses %+q %q; %q is due", c.Path, refusalOf(c), r)
			}
		}
	}
	for path, r := range want {
		if !held[path] {
			t.Errorf("the vector holds no %+q", path)
		}
		if got := RelativePath(path); got != r {
			t.Errorf("%+q: %q; %q is due", path, got, r)
		}
	}
}
