// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"encoding/json"
	"slices"
	"testing"

	"github.com/cyfr/codex/internal/access"
	"github.com/cyfr/codex/internal/repotest"
)

// The bar's name, the status a barred home ends with and the lines a
// declaration prints are contracts/vectors/restore_barrier.json's. The restore
// reads each of its accepted outputs as the CYFRs it declares, in order, and
// refuses each refused one: a count that is not the number of lines before it,
// a run that declared some CYFRs and printed no count, an id alone, and a CYFR
// declared twice.
func TestADeclarationIsReadAsTheVectorsHaveIt(t *testing.T) {
	var f struct {
		Name           string `json:"name"`
		BarredExit     int    `json:"barred_exit"`
		DeclaredPrefix string `json:"declared_prefix"`
		CountPrefix    string `json:"count_prefix"`
		IDPattern      string `json:"id_pattern"`
		Outputs        struct {
			Accepted []struct {
				Why      string      `json:"why"`
				Output   string      `json:"output"`
				Declared [][2]string `json:"declared"`
			} `json:"accepted"`
			Refused []struct {
				Why    string `json:"why"`
				Output string `json:"output"`
			} `json:"refused"`
		} `json:"outputs"`
	}
	if err := json.Unmarshal(repotest.Vector(t, "restore_barrier.json"), &f); err != nil {
		t.Fatal(err)
	}
	if len(f.Outputs.Accepted) == 0 || len(f.Outputs.Refused) == 0 {
		t.Fatal("restore_barrier.json has no accepted or no refused outputs")
	}
	if f.BarredExit != access.ExitRefused {
		t.Errorf("a barred home ends with %d, and the vectors have %d", access.ExitRefused, f.BarredExit)
	}
	for _, c := range []struct{ what, got, want string }{
		{"the bar", restoreBarrier, f.Name},
		{"a declaration's line", restoreDeclared, f.DeclaredPrefix},
		{"the count's line", restoreCount, f.CountPrefix},
		{"an id", restoreIDPattern.String(), f.IDPattern},
		{"the scenarios' declaration", testMarked, f.DeclaredPrefix + "scenarioscenario:" + testRestored + "\n" + f.CountPrefix + "1\n"},
	} {
		if c.got != c.want {
			t.Errorf("%s is %q, and the vectors have %q", c.what, c.got, c.want)
		}
	}
	for _, v := range f.Outputs.Accepted {
		var want []declaredRestore
		for _, pair := range v.Declared {
			want = append(want, declaredRestore{pair[0], pair[1]})
		}
		if got, err := readDeclaration(v.Output); err != nil || !slices.Equal(got, want) {
			t.Errorf("%s: %q read as %v (%v), want %v", v.Why, v.Output, got, err, want)
		}
	}
	for _, v := range f.Outputs.Refused {
		if got, err := readDeclaration(v.Output); err == nil {
			t.Errorf("%s: %q read as %v, want it refused", v.Why, v.Output, got)
		}
	}
}
