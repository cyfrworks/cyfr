// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"testing"
)

// The keeper is asked of the VM of the session itself, for this start and the
// opening of the home that asks, and a VM wakes for an open alone.
func TestAnOpenWakesItsVMAndAStatusDoesNot(t *testing.T) {
	v := loadVectors(t)
	for name, want := range map[string][]bool{
		"an_open_says_what_the_vm_of_its_session_is_attested_to_be":         {true, true, true, true, true},
		"a_status_says_what_the_vm_of_an_owners_sessions_is_attested_to_be": {true, false, false},
	} {
		ran := false
		for _, c := range append(decodeCases(t, v.Session), decodeCases(t, v.Control)...) {
			if c.Name != name {
				continue
			}
			ran = true
			r := newRig(t, v, c.Given)
			for i, st := range c.Steps {
				r.step(t, i, st)
			}
			if len(r.keeper.attests) != len(want) {
				t.Fatalf("%s: the keeper was asked %d times, want %d", name, len(r.keeper.attests), len(want))
			}
			for i, req := range r.keeper.attests {
				if req.Wakes == nil || *req.Wakes != want[i] || req.Place != c.Given.SessionIDs[0] || req.Boot != r.boot || req.Generation != 3 {
					t.Errorf("%s: ask %d is %+v", name, i, req)
				}
			}
		}
		if !ran {
			t.Errorf("no case is called %s", name)
		}
	}
}
