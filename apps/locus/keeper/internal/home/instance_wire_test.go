// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package home

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// The kept folders and athanors CYFR sends name their CYFR
// (crates/prima/src/locus/instance.rs): each kept folder is an id ValidID
// takes, one past its bound is not, and the same local athanor of two CYFRs is
// two disks.
type instanceWireVectors struct {
	Encode []struct {
		Instance string `json:"instance"`
		Local    string `json:"local"`
		Wire     string `json:"wire"`
	} `json:"encode"`
	EncodeHome []struct {
		Name string `json:"name"`
		Wire string `json:"wire"`
	} `json:"encode_home"`
	HomeOverBound []struct {
		Name string `json:"name"`
		Wire string `json:"wire"`
	} `json:"home_over_bound"`
}

func loadInstanceWire(t *testing.T) instanceWireVectors {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("..", "..", "..", "..", "..", "contracts", "vectors", "instance_wire.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v instanceWireVectors
	if err := json.Unmarshal(data, &v); err != nil {
		t.Fatal(err)
	}
	return v
}

func TestInstanceWireKeptFoldersAreKeptHomeIDs(t *testing.T) {
	v := loadInstanceWire(t)
	if len(v.EncodeHome) == 0 || len(v.HomeOverBound) == 0 {
		t.Fatal("the vectors hold no kept folders")
	}
	for _, e := range v.EncodeHome {
		if !ValidID(e.Wire) {
			t.Errorf("%s: %q is no kept home id", e.Name, e.Wire)
		}
	}
	for _, o := range v.HomeOverBound {
		if ValidID(o.Wire) {
			t.Errorf("%s: %q taken as a kept home id", o.Name, o.Wire)
		}
	}
}

func TestInstanceWireAthanorsOfTwoCYFRsAreTwoDisks(t *testing.T) {
	v := loadInstanceWire(t)
	pairs := 0
	for _, a := range v.Encode {
		for _, b := range v.Encode {
			if a.Local == b.Local && a.Instance < b.Instance {
				pairs++
				if Person(a.Wire) == Person(b.Wire) {
					t.Errorf("%q and %q hash to one disk", a.Wire, b.Wire)
				}
			}
		}
	}
	if pairs == 0 {
		t.Fatal("the vectors hold no local athanor of two CYFRs")
	}
}
