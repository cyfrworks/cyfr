// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"slices"
	"strings"
	"sync"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// unreached is what one route's space asked for by name and did not reach
// (control.go): each told once, MaxUnreached of them at most.
type unreached struct {
	tell func(protocol.RefusedHost)
	// search are the domains a space's resolver tries a name below that it did
	// not find.
	search []string
	mu     sync.Mutex
	told   []string
}

// asked tells of a name a query asked for, but one that is a resolver's next
// try at one that was told.
func (u *unreached) asked(name, reason string) {
	u.add(name, reason, func(told string) bool {
		below, is := strings.CutPrefix(name, told+".")
		return is && slices.Contains(u.search, below)
	})
}

// dialled tells of a name a connection asked for.
func (u *unreached) dialled(name, reason string) {
	u.add(name, reason, func(string) bool { return false })
}

func (u *unreached) add(name, reason string, again func(told string) bool) {
	refused := protocol.RefusedHost{Host: name, Reason: reason}
	if !refused.Valid() || strings.HasSuffix(name, ".arpa") {
		return
	}
	u.mu.Lock()
	defer u.mu.Unlock()
	if len(u.told) == MaxUnreached || slices.Contains(u.told, name) || slices.ContainsFunc(u.told, again) {
		return
	}
	u.told = append(u.told, name)
	u.tell(refused)
}

// searchDomains are those resolvConf names, its last line's of them, as a
// resolver reads it.
func searchDomains(resolvConf string) []string {
	var domains []string
	for line := range strings.Lines(resolvConf) {
		if words := strings.Fields(line); len(words) > 0 && (words[0] == "search" || words[0] == "domain") {
			domains = nil
			for _, domain := range words[1:] {
				domains = append(domains, strings.ToLower(strings.TrimSuffix(domain, ".")))
			}
		}
	}
	return domains
}
