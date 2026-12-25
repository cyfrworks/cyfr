// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package fakehome

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/cyfrworks/cyfr/enterprise/internal/control/controltest"
)

func contract(t *testing.T) *controltest.Contract {
	t.Helper()
	c, err := controltest.Read()
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestEveryDescriptionAHomeOpensByReads(t *testing.T) {
	c := contract(t)
	for _, one := range c.Descriptions {
		cameBy := 0
		if one.Hosted {
			cameBy = c.Descriptors.Description
		}
		d, err := describes(c, one.Description, cameBy)
		if err != nil {
			t.Errorf("%s: %v", one.Why, err)
		}
		if one.Hosted && (d.ListenerFD != c.Descriptors.Listener || d.StatusFD != c.Descriptors.Status || d.Host == "") {
			t.Errorf("%s: it is not handed over as the contract has it: %+v", one.Why, d)
		}
	}
}

func TestEveryDescriptionThatIsWrongIsRefusedByWhatIsWrongWithIt(t *testing.T) {
	c := contract(t)
	for _, one := range c.DescriptionsRefused {
		_, err := describes(c, one.Description, one.CameBy)
		var why *refused
		if !errors.As(err, &why) || why.names != one.Names {
			t.Errorf("%s, %s: %v", one.Names, one.Why, err)
		}
	}
	for _, one := range c.DescriptionsUnread {
		if _, err := describes(c, []byte(one.Text), 0); err == nil || errors.As(err, new(*refused)) {
			t.Errorf("%s: %v", one.Why, err)
		}
	}
}

func TestADescriptionHasSoManyBytesAtTheMost(t *testing.T) {
	c := contract(t)
	least := string(c.Descriptions[0].Description)
	if !json.Valid([]byte(least)) {
		t.Fatal(least)
	}
	for more, reads := range map[int]bool{0: true, 1: false} {
		_, err := describes(c, []byte(least+strings.Repeat(" ", c.Bounds.DescriptionBytes+more-len(least))), 0)
		if (err == nil) != reads {
			t.Errorf("with %d more: %v", more, err)
		}
	}
}
