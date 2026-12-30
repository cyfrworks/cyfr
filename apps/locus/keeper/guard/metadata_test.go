// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"net/netip"
	"strings"
	"testing"
)

// The metadata addresses are the table's metadata rows, each family's, an
// embedding of an IPv4 one among the IPv6, and no other address: a private
// one is not one.
func TestTheMetadataAddressesAreTheTablesRows(t *testing.T) {
	for _, c := range []struct {
		ip   string
		want bool
	}{
		{"169.254.169.254", true},
		{"169.254.0.1", true},
		{"100.100.100.200", true},
		{"192.0.0.192", true},
		{"168.63.129.16", true},
		{"fe80::1", true},
		{"fe80::1%lo", true},
		{"fe80::a9fe:a9fe%1", true},
		{"fd00:ec2::254", true},
		{"fd20:ce::254", true},
		{"::ffff:169.254.169.254", true},
		{"64:ff9b::a9fe:a9fe", true},
		{"64:ff9b::a83f:8110", true},
		{"64:ff9b:1:6464:64:c800::", true},
		{"100.100.100.201", false},
		{"168.63.129.17", false},
		{"fd20:ce::253", false},
		{"10.0.0.1", false},
		{"127.0.0.1", false},
		{"8.8.8.8", false},
		{"::1", false},
		{"2001:db8::1%eth0", false},
		{"2001:db8::1", false},
		{"64:ff9b::808:808", false},
	} {
		if got := Metadata(netip.MustParseAddr(c.ip)); got != c.want {
			t.Errorf("%s is a metadata address: %v; want %v", c.ip, got, c.want)
		}
	}
	for _, rows := range [][]string{metadataV4, metadataV6} {
		for _, row := range rows {
			text, _, _ := strings.Cut(row, "/")
			if !Metadata(netip.MustParseAddr(text)) {
				t.Errorf("the row %s holds no address of its own", row)
			}
		}
	}
}
