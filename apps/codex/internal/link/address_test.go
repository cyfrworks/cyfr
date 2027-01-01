// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"encoding/json"
	"net/netip"
	"testing"

	"github.com/cyfr/codex/internal/repotest"
)

// The list of where nobody goes is the home's own, address by address and in
// whatever an address carries.
func TestAnAddressIsWhatTheHomeSaysOfIt(t *testing.T) {
	var vectors struct {
		Addresses []struct{ Address, Refused string }
		Carriers  []struct {
			Form, Around, Refused string
			At                    []int
			Inverted              bool
		}
	}
	if err := json.Unmarshal(repotest.Vector(t, "egress_blocks.json"), &vectors); err != nil {
		t.Fatal(err)
	}
	seen, named := map[judged]int{}, map[netip.Addr]bool{}
	for _, row := range vectors.Addresses {
		at := netip.MustParseAddr(row.Address)
		named[at] = true
		seen[judged(row.Refused)]++
		if what := judge(at); what != judged(row.Refused) {
			t.Errorf("%s is %q, want %q", at, what, row.Refused)
		}
		if !at.Is4() {
			continue
		}
		for _, carrier := range vectors.Carriers {
			bytes, four := netip.MustParseAddr(carrier.Around).As16(), at.As4()
			for i, place := range carrier.At {
				if bytes[place] = four[i]; carrier.Inverted {
					bytes[place] = ^four[i]
				}
			}
			carried := netip.AddrFrom16(bytes)
			what := judge(carried)
			switch carrier.Refused {
			case "as_carried":
				if what != judged(row.Refused) {
					t.Errorf("%s in %s is %q, want %q", at, carrier.Form, what, row.Refused)
				}
			case "always":
				if what == public || what == private || MayLead(carried) {
					t.Errorf("%s in %s is %q", at, carrier.Form, what)
				}
			default:
				t.Fatalf("%s is refused %q", carrier.Form, carrier.Refused)
			}
		}
	}
	if len(seen) != 10 || len(vectors.Carriers) == 0 {
		t.Errorf("the vectors have %v, and %d carriers", seen, len(vectors.Carriers))
	}
	// A range that is added here is added there.
	for _, it := range ranges {
		if at := it.in.Addr(); it.in.Bits() > 0 && !named[at] {
			t.Errorf("%s has no row", it.in)
		}
	}
	for at, goes := range map[string][2]bool{
		"1.1.1.1": {true, true}, "64:ff9b::1.1.1.1": {true, true}, "192.0.2.1": {true, true},
		"10.1.2.3": {true, false}, "fd00::5": {true, false}, "64:ff9b::10.1.2.3": {true, false},
		"198.18.0.1": {false, true}, "198.19.255.255": {false, true}, "64:ff9b:1::1.1.1.1": {false, true}, "2001:2::1": {false, true},
		"198.20.0.0": {true, true}, "64:ff9b:2::1": {}, "2001:2:1::1": {}, "64:ff9b:1::1%eth0": {},
		"64:ff9b::169.254.169.254": {}, "fec0::1": {}, "fe80::1%eth0": {}, "2606:4700::1%eth0": {},
	} {
		at := netip.MustParseAddr(at)
		if is := [2]bool{MayLead(at), MayName(at)}; is != goes {
			t.Errorf("a link leads to %s, and a name: %v, want %v", at, is, goes)
		}
	}
}
