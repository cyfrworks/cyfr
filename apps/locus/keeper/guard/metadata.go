// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"net/netip"
	"strconv"
	"strings"
)

// Metadata is whether ip is a metadata address: one of the table's
// metadata rows (table_gen.go) holds it, an
// IPv4 address by the IPv4 rows and any other by the IPv6 rows, which hold
// each embedding of the IPv4 ones. The runtime service refuses to connect a
// fetch to one whatever pin names it, as Prima refuses it whatever the
// operator listed (crates/prima/src/net.rs). An address is read without its
// zone, so a scope names no other address.
func Metadata(ip netip.Addr) bool {
	ip = ip.WithZone("")
	rows := metadataV6
	if ip.Is4() {
		rows = metadataV4
	}
	for _, row := range rows {
		if inRow(ip, row) {
			return true
		}
	}
	return false
}

// inRow is whether ip is in row, `address/length` or `address/mask` as
// iptables and ip6tables take them.
func inRow(ip netip.Addr, row string) bool {
	text, suffix, _ := strings.Cut(row, "/")
	base, err := netip.ParseAddr(text)
	if err != nil || base.Is4() != ip.Is4() {
		return false
	}
	if bits, err := strconv.Atoi(suffix); err == nil {
		prefix, err := base.Prefix(bits)
		return err == nil && prefix.Contains(ip)
	}
	mask, err := netip.ParseAddr(suffix)
	if err != nil || mask.Is4() != ip.Is4() {
		return false
	}
	a, b, m := ip.AsSlice(), base.AsSlice(), mask.AsSlice()
	for i := range a {
		if a[i]&m[i] != b[i]&m[i] {
			return false
		}
	}
	return true
}
