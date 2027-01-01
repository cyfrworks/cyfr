// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"net/netip"
	"slices"
)

// judged is what an address is: public, private, or why nobody goes there.
type judged string

const (
	public        judged = ""
	private       judged = "private"
	metadata      judged = "metadata"
	unspecified   judged = "unspecified"
	loopback      judged = "loopback"
	linkLocal     judged = "link_local"
	multicast     judged = "multicast"
	broadcast     judged = "broadcast"
	documentation judged = "documentation"
	reserved      judged = "reserved"
)

// metadataAt are the addresses by which a cloud's own machine gives keys away,
// whatever a range around one would say of it.
var metadataAt = addresses("169.254.169.254", "169.254.170.2", "100.100.100.200", "192.0.0.192", "168.63.129.16", "fd00:ec2::254", "fd20:ce::254")

// ranged is a range and what it is. The first that an address is in decides.
type ranged struct {
	in   netip.Prefix
	what judged
}

var ranges = []ranged{
	{netip.MustParsePrefix("10.0.0.0/8"), private},
	{netip.MustParsePrefix("172.16.0.0/12"), private},
	{netip.MustParsePrefix("192.168.0.0/16"), private},
	// What providers, and Tailscale's networks, give to computers that the
	// internet does not reach (RFC 6598).
	{netip.MustParsePrefix("100.64.0.0/10"), private},
	{netip.MustParsePrefix("0.0.0.0/8"), unspecified},
	{netip.MustParsePrefix("127.0.0.0/8"), loopback},
	{netip.MustParsePrefix("169.254.0.0/16"), linkLocal},
	{netip.MustParsePrefix("255.255.255.255/32"), broadcast},
	{netip.MustParsePrefix("224.0.0.0/4"), multicast},
	{netip.MustParsePrefix("192.0.2.0/24"), documentation},
	{netip.MustParsePrefix("198.51.100.0/24"), documentation},
	{netip.MustParsePrefix("203.0.113.0/24"), documentation},
	{netip.MustParsePrefix("192.0.0.0/24"), reserved},
	{netip.MustParsePrefix("192.88.99.0/24"), reserved},
	{netip.MustParsePrefix("198.18.0.0/15"), reserved},
	{netip.MustParsePrefix("240.0.0.0/4"), reserved},
	{netip.MustParsePrefix("0.0.0.0/0"), public},

	{netip.MustParsePrefix("fc00::/7"), private},
	{netip.MustParsePrefix("::/128"), unspecified},
	{netip.MustParsePrefix("::1/128"), loopback},
	{netip.MustParsePrefix("fe80::/10"), linkLocal},
	{netip.MustParsePrefix("ff00::/8"), multicast},
	{netip.MustParsePrefix("2001:db8::/32"), documentation},
	{netip.MustParsePrefix("3fff::/20"), documentation},
	// The anycast addresses of port control, TURN and service registration,
	// then AMT, AS112, ORCHIDv2 and drones' remote ids: of the IETF's own
	// assignments the ones that are reached from anywhere.
	{netip.MustParsePrefix("2001:1::1/128"), public},
	{netip.MustParsePrefix("2001:1::2/128"), public},
	{netip.MustParsePrefix("2001:1::3/128"), public},
	{netip.MustParsePrefix("2001:3::/32"), public},
	{netip.MustParsePrefix("2001:4:112::/48"), public},
	{netip.MustParsePrefix("2001:20::/28"), public},
	{netip.MustParsePrefix("2001:30::/28"), public},
	{netip.MustParsePrefix("2001::/23"), reserved},
	// Every global unicast address is in this one. What is outside it is routed
	// nowhere, a network's own to translate or given out by nobody yet.
	{netip.MustParsePrefix("2000::/3"), public},
	{netip.MustParsePrefix("::/0"), reserved},
}

func addresses(of ...string) []netip.Addr {
	var all []netip.Addr
	for _, at := range of {
		all = append(all, netip.MustParseAddr(at))
	}
	return all
}

// judge is what at is, by the list that a CYFR holds its own requests to
// (crates/prima/src/net.rs, judge; contracts/vectors/egress_blocks.json). It is
// judged by every address it carries: a cloud's before all, then one that nobody
// goes to, then a private one.
func judge(at netip.Addr) judged {
	all := carried(at)
	if slices.ContainsFunc(all, func(at netip.Addr) bool { return slices.Contains(metadataAt, at) }) {
		return metadata
	}
	said := public
	for _, at := range all {
		in := slices.IndexFunc(ranges, func(it ranged) bool { return it.in.Contains(at) })
		switch what := ranges[in].what; what {
		case public:
		case private:
			said = private
		default:
			return what
		}
	}
	return said
}

// carried is what at is judged by: in its place the IPv4 address that an
// IPv4-mapped, a NAT64 or a 6to4 address carries, and beside it the one in the
// last half of an ISATAP address (RFC 5214), under any prefix. Where a network's
// own NAT64 puts it is that network's to say, so none is read of one.
func carried(at netip.Addr) []netip.Addr {
	at = at.WithZone("")
	if at.Is4() {
		return []netip.Addr{at}
	}
	b := at.As16()
	embedded := func(from int) netip.Addr { return netip.AddrFrom4([4]byte(b[from : from+4])) }
	of := []netip.Addr{at}
	switch {
	case at.Is4In6(), nat64.Contains(at):
		of[0] = embedded(12)
	case sixToFour.Contains(at):
		of[0] = embedded(2)
	}
	if (b[8] == 0 || b[8] == 2) && b[9] == 0 && b[10] == 0x5e && b[11] == 0xfe {
		of = append(of, embedded(12))
	}
	return of
}

var (
	nat64     = netip.MustParsePrefix("64:ff9b::/96")
	sixToFour = netip.MustParsePrefix("2002::/16")
)

// MayLead is whether a link may lead to at, which it names itself: to a public
// address, or to a private one, as a link does whose CYFR has a relay of its
// own. Both ends go by it: the app goes to no other, and no CYFR has its relay
// at one. One for documentation may be named as well: nothing is there, and the links
// of contracts/vectors/link.json name such.
func MayLead(at netip.Addr) bool {
	what := judge(at)
	return at.Zone() == "" && (what == public || what == private || what == documentation)
}

// standIns are what a computer's own network answers a name with in the place of
// where that is: a program that takes all of its traffic gives each name one of
// the addresses for benchmarks, and a network that has IPv6 alone one of its own
// NAT64's (RFC 8215, RFC 5180).
var standIns = []netip.Prefix{
	netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("64:ff9b:1::/48"),
	netip.MustParsePrefix("2001:2::/48"),
}

// MayName is whether a name may lead to at: to a public address, or to a
// stand-in for one. Whoever answers names here carries the traffic too, and the
// relay there has to show the name's certificate all the same.
func MayName(at netip.Addr) bool {
	standsIn := slices.ContainsFunc(standIns, func(of netip.Prefix) bool { return of.Contains(at) })
	return standsIn || MayLead(at) && judge(at) != private
}

// IsPrivate is whether at is in a network of somebody's own, where a link has to
// name it: no name that leads there is followed.
func IsPrivate(at netip.Addr) bool { return at.IsValid() && judge(at) == private }

// IsPublic is whether at is reached from anywhere.
func IsPublic(at netip.Addr) bool { return at.IsValid() && judge(at) == public }
