// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package replica

import (
	"encoding/json"
	"os"
	"testing"
	"time"
)

// A home is held to the same numbers (crates/arca/src/replica/bucket.rs).
func TestTheBoundsAreThoseOfTheHome(t *testing.T) {
	text, err := os.ReadFile("../../../contracts/vectors/replica_wire.json")
	if err != nil {
		t.Fatal(err)
	}
	var wire struct{ Bounds map[string]int64 }
	if err := json.Unmarshal(text, &wire); err != nil {
		t.Fatal(err)
	}
	held := map[string]int64{
		"head_bytes":       mostHead,
		"key_bytes":        mostKey,
		"list_bytes":       mostPage,
		"small_ms":         smallWithin.Milliseconds(),
		"body_ms":          bodyWithin.Milliseconds(),
		"body_ms_each_mib": time.Duration(bodyEach).Milliseconds(),
	}
	for name, is := range wire.Bounds {
		if held[name] != is {
			t.Errorf("%s: the vectors have %d, and this is held to %d", name, is, held[name])
		}
	}
	if len(wire.Bounds) != len(held) {
		t.Errorf("the vectors have %d bounds", len(wire.Bounds))
	}
}
