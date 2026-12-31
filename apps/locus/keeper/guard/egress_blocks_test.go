// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"encoding/json"
	"net/netip"
	"os"
	"slices"
	"strings"
	"testing"
)

// refuses is which of the rows of ip's own family refuse it, in the order the
// guard installs their rules: a metadata row before a private one, nil for
// none. iptables is given the IPv4 rows alone, and ip6tables the others.
func refuses(ip netip.Addr) (class *string, rows []string) {
	metadata, private := metadataV6, privateV6
	if ip.Is4() {
		metadata, private = metadataV4, privateV4
	}
	for _, held := range []struct {
		class string
		rows  []string
	}{{"metadata", metadata}, {"private", private}} {
		for _, row := range held.rows {
			if inRow(ip, row) {
				rows = append(rows, row)
				if class == nil {
					class = &held.class
				}
			}
		}
	}
	return class, rows
}

// Each row is of the family its list is for, in its address and in its mask.
func TestEachRowOfTheTableIsOfItsListsFamily(t *testing.T) {
	for name, list := range map[string]struct {
		rows []string
		is4  bool
	}{"metadataV4": {metadataV4, true}, "privateV4": {privateV4, true}, "metadataV6": {metadataV6, false}, "privateV6": {privateV6, false}} {
		if len(list.rows) == 0 {
			t.Errorf("%s has no row", name)
		}
		for _, row := range list.rows {
			text, suffix, _ := strings.Cut(row, "/")
			if ip, err := netip.ParseAddr(text); err != nil || ip.Is4() != list.is4 {
				t.Errorf("the row %s of %s is of another family (%v)", row, name, err)
			} else if !inRow(ip, row) {
				t.Errorf("the row %s of %s holds not even its own address: its length or its mask %s is of another family", row, name, suffix)
			}
		}
	}
}

// The table is the one Prima's judgment of an address is held to beside it
// (crates/prima/src/net.rs), by contracts/vectors/egress_blocks.json: each
// address there is in the class it has, by itself and in every form an IPv6
// address carries it, and no row of the table is for an address it lacks.
func TestTheTableIsTheOnePrimaIsHeldTo(t *testing.T) {
	data, err := os.ReadFile("../../../../contracts/vectors/egress_blocks.json")
	if err != nil {
		t.Fatal(err)
	}
	var vector struct {
		Addresses []struct {
			Address netip.Addr `json:"address"`
			Refused *string    `json:"refused"`
			Guard   *string    `json:"guard"`
		} `json:"addresses"`
		Carriers []struct {
			Form     string     `json:"form"`
			Around   netip.Addr `json:"around"`
			At       [4]int     `json:"at"`
			Inverted bool       `json:"inverted"`
			Guard    string     `json:"guard"`
		} `json:"carriers"`
	}
	if err := json.Unmarshal(data, &vector); err != nil {
		t.Fatal(err)
	}
	if len(vector.Addresses) == 0 || len(vector.Carriers) == 0 {
		t.Fatal("egress_blocks.json has no address or no carrier")
	}
	named := func(class *string) string {
		if class == nil {
			return "none"
		}
		return *class
	}
	hit := map[string]bool{}
	judge := func(ip netip.Addr, want *string, as string) {
		t.Helper()
		class, rows := refuses(ip)
		for _, row := range rows {
			hit[row] = true
		}
		if named(class) != named(want) {
			t.Errorf("%s%s is in the class %s of the table's, want %s", ip, as, named(class), named(want))
		}
		if metadata := named(class) == "metadata"; Metadata(ip) != metadata {
			t.Errorf("%s%s is a metadata address: %v, and its row says %v", ip, as, !metadata, metadata)
		}
	}
	private := "private"
	for _, c := range vector.Addresses {
		if c.Guard != nil && c.Refused == nil {
			t.Errorf("the guard refuses %s, which Prima lets through", c.Address)
		}
		judge(c.Address, c.Guard, "")
		if !c.Address.Is4() {
			continue
		}
		for _, carrier := range vector.Carriers {
			bytes := carrier.Around.As16()
			for i, b := range c.Address.As4() {
				if carrier.Inverted {
					b = ^b
				}
				bytes[carrier.At[i]] = b
			}
			want := c.Guard
			switch carrier.Guard {
			case "as_carried":
			case "always":
				if want == nil {
					want = &private
				}
			default:
				t.Fatalf("the guard refuses what %s carries %q", carrier.Form, carrier.Guard)
			}
			judge(netip.AddrFrom16(bytes), want, " ("+carrier.Form+" of "+c.Address.String()+")")
		}
	}
	for _, row := range slices.Concat(metadataV4, metadataV6, privateV4, privateV6) {
		if !hit[row] {
			t.Errorf("no address of egress_blocks.json is in the row %s", row)
		}
	}
	for _, row := range slices.Concat(privateV4, privateV6) {
		if slices.Contains(metadataV4, row) || slices.Contains(metadataV6, row) {
			t.Errorf("the metadata row %s is a private one too, whose rule never decides", row)
		}
	}
}
