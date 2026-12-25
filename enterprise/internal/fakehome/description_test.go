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
		if d.Opens != one.Opens {
			t.Errorf("%s: it opens: %v", one.Why, d.Opens)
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

// An address has one spelling, as crates/prima/src/identity/grammar.rs has it.
func TestAnAddressHasOneSpelling(t *testing.T) {
	for _, one := range []struct {
		said         string
		home, longer bool
	}{
		{"https://accounts.example", true, true}, {"http://accounts.example", true, true},
		{"https://accounts.example:8443", true, true}, {"https://accounts.example:80", true, true}, {"http://a:443", true, true},
		{"https://accounts.example/a/b.c~d/%41", false, true}, {"https://accounts.example/@a:b;c=d,e", false, true},
		{"https://accounts.example:443", false, false}, {"http://accounts.example:80", false, false},
		{"https://accounts.example:0443", false, false}, {"https://accounts.example:", false, false},
		{"https://accounts.example:99999", false, false}, {"https://accounts.example:x", false, false},
		{"https://accounts.example:1:2", false, false}, {"https://Accounts.example", false, false},
		{"HTTPS://accounts.example", false, false}, {"ftp://accounts.example", false, false}, {"accounts.example", false, false},
		{"https://", false, false}, {"https://me@accounts.example", false, false}, {"https://[::1]", false, false},
		{"https://accounts.example/", false, false}, {"https://accounts.example/a/", false, false},
		{"https://accounts.example//a", false, false}, {"https://accounts.example/a?b", false, false},
		{"https://accounts.example/a#b", false, false}, {"https://accounts.example/%4", false, false},
		{"https://accounts.example/a b", false, false}, {"https://accounts.example?a", false, false},
		{"https://accounts.example/" + strings.Repeat("a", 2_048), false, false}, {"", false, false},
	} {
		if _, is := address(false)(one.said); is != one.home {
			t.Errorf("%.60q is a home's: %v", one.said, is)
		}
		if _, is := address(true)(one.said); is != one.longer {
			t.Errorf("%.60q is an address: %v", one.said, is)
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
