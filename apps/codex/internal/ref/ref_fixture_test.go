// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package ref

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// The shared fixture binds this parser's verdicts to Prima.ComponentRef's
// (its Elixir twin reads the same file from cross_language_drift_test.exs).
// The drift test proves both sources spell the same regexes; this proves
// they reach the same verdicts, a kindless reference, a long form and s:
// refused on both sides. A valid case's version is null when the
// reference names every version.
type fixtureCase struct {
	Ref       string  `json:"ref"`
	Valid     bool    `json:"valid"`
	Kind      string  `json:"kind"`
	Namespace string  `json:"namespace"`
	Name      string  `json:"name"`
	Version   *string `json:"version"`
	Why       string  `json:"why"`
}

func TestSharedFixtureVerdicts(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "component_refs.json"))
	if err != nil {
		t.Fatalf("read shared fixture: %v", err)
	}

	var fixture struct {
		Cases []fixtureCase `json:"cases"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatalf("decode shared fixture: %v", err)
	}
	if len(fixture.Cases) == 0 {
		t.Fatal("shared fixture has no cases")
	}

	for _, c := range fixture.Cases {
		p := ParseRef(c.Ref)
		err := Validate(p)

		if c.Valid {
			if err != nil {
				t.Errorf("%s: refused (%v) but the fixture says valid", c.Ref, err)
				continue
			}
			if p.Kind != c.Kind {
				t.Errorf("%s: kind %q, fixture says %q", c.Ref, p.Kind, c.Kind)
			}
			if p.Namespace != c.Namespace {
				t.Errorf("%s: namespace %q, fixture says %q", c.Ref, p.Namespace, c.Namespace)
			}
			if p.Name != c.Name {
				t.Errorf("%s: name %q, fixture says %q", c.Ref, p.Name, c.Name)
			}
			if c.Version == nil && p.HasVersion {
				t.Errorf("%s: version %q, fixture says none", c.Ref, p.Version)
			} else if c.Version != nil && (!p.HasVersion || p.Version != *c.Version) {
				t.Errorf("%s: version %q, fixture says %q", c.Ref, p.Version, *c.Version)
			}
		} else if err == nil {
			t.Errorf("%s: validated but the fixture says invalid (%s)", c.Ref, c.Why)
		}
	}
}

// TestVersionOrderingFixture is the ordering half of the binding — the
// Elixir twin lives in cross_language_drift_test.exs. The verdict cases
// cover parsing; this covers CompareVersions against Compendium.Semver,
// including the mixed pair where exactly one side fails the grammar (the
// parsable side ranks higher; only both-fail byte-compares).
func TestVersionOrderingFixture(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "tests", "fixtures", "component_refs.json"))
	if err != nil {
		t.Fatalf("read shared fixture: %v", err)
	}

	var fixture struct {
		VersionOrdering []struct {
			A      string `json:"a"`
			B      string `json:"b"`
			Expect string `json:"expect"`
		} `json:"version_ordering"`
	}
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatalf("decode shared fixture: %v", err)
	}
	if len(fixture.VersionOrdering) == 0 {
		t.Fatal("shared fixture has no version_ordering cases")
	}

	want := map[string]int{"lt": -1, "eq": 0, "gt": 1}

	for _, c := range fixture.VersionOrdering {
		expect, ok := want[c.Expect]
		if !ok {
			t.Fatalf("compare(%s, %s): unknown expect %q", c.A, c.B, c.Expect)
		}
		if got := CompareVersions(c.A, c.B); got != expect {
			t.Errorf("CompareVersions(%q, %q) = %d, fixture says %s", c.A, c.B, got, c.Expect)
		}
	}
}
