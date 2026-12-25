// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import "testing"

func TestTheHomesSocketLetsInWhomTheContractHas(t *testing.T) {
	for _, one := range contract(t).HomeSocket {
		if letIn(one.UID, one.Home) != one.LetIn {
			t.Errorf("%s: let in: %v", one.Why, !one.LetIn)
		}
	}
}

func TestTheRestoreBarIsUpWhereTheContractHasIt(t *testing.T) {
	c := contract(t)
	for _, one := range c.RestoreBar.Cases {
		if barred(one.Value) != one.Barred {
			t.Errorf("%s: barred: %v", one.Why, !one.Barred)
		}
	}
	if c.Code("restore_barred") != c.RestoreBar.Code {
		t.Errorf("a home that is barred ends with %d, and with %d", c.Code("restore_barred"), c.RestoreBar.Code)
	}
}
