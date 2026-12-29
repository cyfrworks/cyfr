// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package role

import "sync"

// Nonces are the nonces one listener has seen within its header window, each of
// the home that said it: a header verifies while its timestamp is within the
// window of the clock, so from the moment a nonce is seen it can verify for two
// windows at most, and it is refused of that home for that long.
type Nonces struct {
	window int64
	mu     sync.Mutex
	until  map[homesNonce]int64
}

type homesNonce struct{ home, nonce string }

// NewNonces is an empty table for a header window of windowMs.
func NewNonces(windowMs int64) *Nonces {
	return &Nonces{window: windowMs, until: map[homesNonce]int64{}}
}

// Fresh reports whether nonce is seen of home for the first time at now, in
// Unix milliseconds, recording it when it is; every nonce past its two windows
// is swept first.
func (n *Nonces) Fresh(home, nonce string, now int64) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	for seen, until := range n.until {
		if until < now {
			delete(n.until, seen)
		}
	}
	it := homesNonce{home, nonce}
	if _, seen := n.until[it]; seen {
		return false
	}
	n.until[it] = now + 2*n.window
	return true
}
