// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package protocol

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// The ids CYFR sends name their CYFR (crates/prima/src/locus/instance.rs): to
// the keeper they stay opaque, and each must still be an athanor's id it takes.
type instanceWireVectors struct {
	Encode []struct {
		Name     string `json:"name"`
		Instance string `json:"instance"`
		Wire     string `json:"wire"`
	} `json:"encode"`
	OverBound []struct {
		Name string `json:"name"`
		Wire string `json:"wire"`
	} `json:"over_bound"`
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

// Every encoding CYFR sends, at the producers' longest too, is an athanor
// id the keeper takes; one past the wire's bound is refused.
func TestInstanceWireAthanorsAreAthanorIDs(t *testing.T) {
	v := loadInstanceWire(t)
	if len(v.Encode) == 0 || len(v.OverBound) == 0 {
		t.Fatal("the vectors hold no encodings")
	}
	longest := 0
	for _, e := range v.Encode {
		if !athanorPattern.MatchString(e.Wire) {
			t.Errorf("%s: %q is no athanor id the keeper takes", e.Name, e.Wire)
		}
		longest = max(longest, len(e.Wire))
	}
	if longest != 256 {
		t.Errorf("the longest encoding is %d bytes, want 256", longest)
	}
	for _, o := range v.OverBound {
		if athanorPattern.MatchString(o.Wire) {
			t.Errorf("%s: %d bytes taken as an athanor id", o.Name, len(o.Wire))
		}
	}
}
