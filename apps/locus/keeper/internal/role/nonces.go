// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package role

import "sync"

// Nonces are the nonces one listener has seen within its header window: a
// header verifies while its timestamp is within the window of the clock,
// so from the moment a nonce is seen it can verify for two windows at most,
// and it is refused for that long. worker_api.json's nonces hold the rule,
// which Locus.Listener keeps too.
type Nonces struct {
	window int64
	mu     sync.Mutex
	until  map[string]int64
}

// NewNonces is an empty table for a header window of windowMs.
func NewNonces(windowMs int64) *Nonces {
	return &Nonces{window: windowMs, until: map[string]int64{}}
}

// Fresh reports whether nonce is seen for the first time at now, in Unix
// milliseconds, recording it when it is; every nonce past its two windows
// is swept first.
func (n *Nonces) Fresh(nonce string, now int64) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	for seen, until := range n.until {
		if until < now {
			delete(n.until, seen)
		}
	}
	if _, seen := n.until[nonce]; seen {
		return false
	}
	n.until[nonce] = now + 2*n.window
	return true
}
