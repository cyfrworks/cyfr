// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"net"
	"regexp"
	"strconv"

	"tailscale.com/tailcfg"
)

// RelayVar is the .env name of a relay of the operator's own: the name its
// certificate is for, with a port after it where it serves on another than 443.
// With it set the service runs on that relay alone, and tailcat.dev and
// Tailscale's relays are asked for nothing.
const RelayVar = "CYFR_LINK_RELAY"

// RelayRule is what RelayVar takes, as a refusal of anything else says it.
const RelayRule = "the name of a relay, such as relay.example.com, or relay.example.com:8443 where it serves on another port than 443; not an address, and no name of this computer"

// ownRegion is the region a relay of the operator's own is, in the range that
// Tailscale leaves to such.
const ownRegion tailcfg.DERPRegionID = 900

var relayName = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$`)

// OwnRelay is a relay of the operator's own.
type OwnRelay struct {
	Host string
	Port int
}

// ParseRelay reads RelayVar's text, one the CYFR app goes to.
func ParseRelay(text string) (OwnRelay, bool) {
	r := OwnRelay{Host: text, Port: 443}
	if host, port, err := net.SplitHostPort(text); err == nil {
		n, err := strconv.Atoi(port)
		if err != nil || n < 1 || n > 65535 || strconv.Itoa(n) != port {
			return OwnRelay{}, false
		}
		r = OwnRelay{Host: host, Port: n}
	}
	if len(r.Host) > 253 || !relayName.MatchString(r.Host) || localName.MatchString(r.Host) {
		return OwnRelay{}, false
	}
	return r, true
}

// localName is a name that every computer takes for itself.
var localName = regexp.MustCompile(`\.localhost$`)

// String is r as RelayVar has it: 443, which goes without saying, left out.
func (r OwnRelay) String() string {
	if r.Port == 443 {
		return r.Host
	}
	return net.JoinHostPort(r.Host, strconv.Itoa(r.Port))
}

// region is the relay region that r is: one relay, which a link names whole, so
// that whoever has the link asks nobody for it. Its certificate is checked
// against its name as any other's.
func (r OwnRelay) region() *tailcfg.DERPRegion {
	node := &tailcfg.DERPNode{Name: "900a", RegionID: ownRegion, HostName: r.Host}
	if r.Port != 443 {
		node.DERPPort = r.Port
	}
	return &tailcfg.DERPRegion{RegionID: ownRegion, RegionCode: "own", RegionName: "own", Nodes: []*tailcfg.DERPNode{node}}
}
