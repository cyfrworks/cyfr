// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package role

import "sync"

// maxHomeNonces is the most nonces of one home held at once: some 136 requests a
// second for as long as each is held, many times what the builds of one home are.
const maxHomeNonces = 8_192

// Nonces are the nonces one listener has seen within its header window, each of
// the home that said it: a header verifies while its timestamp is within the
// window of the clock, so from the moment a nonce is seen it can verify for two
// windows at most, and it is refused of that home for that long.
//
// A home has maxHomeNonces at once. One that has them all is told of no other
// that it is fresh, since it could not be told apart later: it waits until its
// oldest are let go of, and another home's are as they were.
type Nonces struct {
	window int64
	mu     sync.Mutex
	until  map[homesNonce]int64
	held   map[string]int // how many each home has
	seen   []homesNonce   // in the order they were seen
}

type homesNonce struct{ home, nonce string }

// NewNonces is an empty table for a header window of windowMs.
func NewNonces(windowMs int64) *Nonces {
	return &Nonces{window: windowMs, until: map[homesNonce]int64{}, held: map[string]int{}}
}

// Fresh reports whether nonce is seen of home for the first time at now, in
// Unix milliseconds, recording it when it is; every nonce past its two windows
// is swept first. One a home has no more room for is not known to be.
func (n *Nonces) Fresh(home, nonce string, now int64) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	// In the order they were seen is in the order they end, but for a clock that
	// stepped back, which keeps what is behind it a while longer.
	for len(n.seen) > 0 && n.until[n.seen[0]] < now {
		gone := n.seen[0]
		n.seen[0] = homesNonce{}
		n.seen = n.seen[1:]
		delete(n.until, gone)
		if n.held[gone.home]--; n.held[gone.home] == 0 {
			delete(n.held, gone.home)
		}
	}
	it := homesNonce{home, nonce}
	if _, seen := n.until[it]; seen || n.held[home] >= maxHomeNonces {
		return false
	}
	n.until[it] = now + 2*n.window
	n.held[home]++
	n.seen = append(n.seen, it)
	return true
}
