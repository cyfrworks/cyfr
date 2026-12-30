// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"fmt"
	"slices"
	"testing"

	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// A session's answers say the hosts its process was refused, its last answer
// too, and none that spells what it was shown.
func TestASessionsAnswersSayTheHostsItWasRefused(t *testing.T) {
	b := newBuffers(1 << 20)
	o := b.open("home", "ss_1", true, []string{"Bearer sk-CANARY-0123"})
	b.refused(o, "raw.githubusercontent.com")
	b.refused(o, "sk-canary-0123.example.com")
	b.stop(o)
	rd, ready, _ := b.read(o, 0, 1<<20)
	if want := []string{"raw.githubusercontent.com"}; !ready || rd.running || !slices.Equal(rd.refused, want) || !slices.Equal(b.stands(o, 0).refused, want) {
		t.Fatalf("it is read as %+v", rd)
	}
	for i := range 2 * lb.MaxRefusedHosts {
		b.refused(o, fmt.Sprintf("h%d.example.com", i))
	}
	if rd, _, _ := b.read(o, 0, 1<<20); len(rd.refused) != lb.MaxRefusedHosts {
		t.Errorf("%d hosts are said", len(rd.refused))
	}
}
