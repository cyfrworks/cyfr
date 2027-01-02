// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"net"
	"net/netip"
	"regexp"
	"strconv"
	"strings"

	"tailscale.com/tailcfg"
)

// RelayVar is the .env name of a relay of the operator's own: the name its
// certificate is for, with a port after it where it serves on another than 443,
// and @ and its address where that is in a network of their own. The CYFR app
// goes to a relay that a link gives by its name alone at public addresses and
// no others, since a link is anybody's text. With it set the service runs on that
// relay alone, and tailcat.dev and Tailscale's relays are asked for nothing.
const RelayVar = "CYFR_LINK_RELAY"

// RelayRule is what RelayVar takes, as a refusal of anything else says it.
const RelayRule = "the name of a relay, such as relay.example.com, or relay.example.com:8443 where it serves on another port than 443, with its address after it where that is in your own network, as derp.lan@10.0.0.5; not an address alone, and no name of this computer"

// ownRegion is the region a relay of the operator's own is, in the range that
// Tailscale leaves to such.
const ownRegion tailcfg.DERPRegionID = 900

var relayName = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$`)

// OwnRelay is a relay of the operator's own.
type OwnRelay struct {
	Host string
	Port int
	// At is its address, where the link is to say it.
	At netip.Addr
}

// ParseRelay reads RelayVar's text, one the CYFR app goes to (MayLead).
func ParseRelay(text string) (OwnRelay, bool) {
	name, address, isAt := strings.Cut(text, "@")
	r := OwnRelay{Host: name, Port: 443}
	if host, port, err := net.SplitHostPort(name); err == nil {
		n, err := strconv.Atoi(port)
		if err != nil || n < 1 || n > 65535 || strconv.Itoa(n) != port {
			return OwnRelay{}, false
		}
		r.Host, r.Port = host, n
	}
	if isAt {
		at, err := netip.ParseAddr(address)
		if err != nil || at.String() != address || at.Is4In6() || !MayLead(at) {
			return OwnRelay{}, false
		}
		r.At = at
	}
	return r, IsRelayHost(r.Host)
}

// IsRelayHost is whether name is a relay's: a name of the DNS as a certificate has
// it, in lowercase, and none that every computer takes for itself.
func IsRelayHost(name string) bool {
	return len(name) <= 253 && relayName.MatchString(name) && !strings.HasSuffix(name, ".localhost")
}

// String is r as RelayVar has it.
func (r OwnRelay) String() string {
	if r.At.IsValid() {
		return r.Name() + "@" + r.At.String()
	}
	return r.Name()
}

// Name is what r is called, with its port: 443, which goes without saying, left
// out.
func (r OwnRelay) Name() string {
	if r.Port == 443 {
		return r.Host
	}
	return net.JoinHostPort(r.Host, strconv.Itoa(r.Port))
}

// Region is the relay region that r is: one relay, which a link names whole, so
// that whoever has the link asks nobody for it. Its certificate is checked
// against its name as any other's.
func (r OwnRelay) Region() *tailcfg.DERPRegion {
	node := &tailcfg.DERPNode{Name: "900a", RegionID: ownRegion, HostName: r.Host}
	if r.Port != 443 {
		node.DERPPort = r.Port
	}
	// "none" has nobody ask the name for an address of that kind.
	switch {
	case r.At.Is4():
		node.IPv4, node.IPv6 = r.At.String(), "none"
	case r.At.Is6():
		node.IPv4, node.IPv6 = "none", r.At.String()
	}
	return &tailcfg.DERPRegion{RegionID: ownRegion, RegionCode: "own", RegionName: "own", Nodes: []*tailcfg.DERPNode{node}}
}
