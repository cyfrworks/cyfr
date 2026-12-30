// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homes

import (
	"net/netip"
	"sync"
)

const (
	// MostOfAClient is how many connections one client may have at a node at
	// once, whichever homes they are for.
	MostOfAClient = 512
	// mostVisitsOfAClient is how many of a home's may be one client's: a
	// household or an office is at one address, and it leaves room for others.
	mostVisitsOfAClient = mostVisits / 4
)

// itself is the client that the node is where it comes to a home for its
// operator, or to send it on. It is no address.
var itself netip.Addr

// Clients counts what each client has at once, and gives none more than most.
// A client is an IPv4 address, or an IPv6 network of 64 bits, any address of
// which is one machine's to take. A home counts its clients so too.
type Clients struct {
	most int
	mu   sync.Mutex
	has  map[netip.Prefix]int
}

// NewClients is a count by which one client may have so many.
func NewClients(most int) *Clients {
	return &Clients{most: most, has: map[netip.Prefix]int{}}
}

// Takes is whether there was a place for one more of the client's, which it
// has until Leaves.
func (c *Clients) Takes(client netip.Addr) bool {
	of := network(client)
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.has[of] == c.most {
		return false
	}
	c.has[of]++
	return true
}

// Leaves gives back one place of the client's.
func (c *Clients) Leaves(client netip.Addr) {
	of := network(client)
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.has[of]--; c.has[of] == 0 {
		delete(c.has, of)
	}
}

// network is what an address is counted by.
func network(at netip.Addr) netip.Prefix {
	at = at.Unmap().WithZone("")
	bits := at.BitLen()
	if at.Is6() {
		bits = 64
	}
	return netip.PrefixFrom(at, bits).Masked()
}
