// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"container/heap"
	"sync"

	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// nonces are the nonces each owner version's session messages and closes
// carried (Prima's text, "Nonces"): one seen at that version within its
// window is replay, and a version holding lb.MaxNonces live nonces refuses
// another nonce_cache_full. A version's nonces outlive its owner, since a
// close asks nothing of its owner's standing.
//
// What bounds the whole: a nonce is kept only through its header's ts plus
// lb.NonceWindowMs (at that last millisecond it is still replay), and a
// header verifies only while its ts is within lb.WindowMs of the clock, so
// every nonce is let go at most two windows after it was recorded, and at
// most lb.MaxNonces of one version are live at once. The set is bounded
// by time: every check lets go of each nonce past its end, oldest end
// first, whatever its version.
type nonces struct {
	mu   sync.Mutex
	live map[lb.Owner]map[string]int64 // each version's nonces, by the instant each is kept through
	ends nonceEnds
}

type nonceEnd struct {
	owner lb.Owner
	nonce string
	until int64
}

// nonceEnds is a heap of nonces by the instant each is kept through.
type nonceEnds []nonceEnd

func (h nonceEnds) Len() int           { return len(h) }
func (h nonceEnds) Less(i, j int) bool { return h[i].until < h[j].until }
func (h nonceEnds) Swap(i, j int)      { h[i], h[j] = h[j], h[i] }
func (h *nonceEnds) Push(x any)        { *h = append(*h, x.(nonceEnd)) }
func (h *nonceEnds) Pop() any {
	old := *h
	x := old[len(old)-1]
	*h = old[:len(old)-1]
	return x
}

func newNonces() *nonces { return &nonces{live: map[lb.Owner]map[string]int64{}} }

// check is why inv's nonce is refused at now, "" for none, recording
// nothing.
func (n *nonces) check(inv lb.Invoke, now int64) string {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.codeLocked(inv, now)
}

// record keeps inv's nonce through its ts plus the window, or answers why
// it is refused.
func (n *nonces) record(inv lb.Invoke, now int64) string {
	n.mu.Lock()
	defer n.mu.Unlock()
	if code := n.codeLocked(inv, now); code != "" {
		return code
	}
	held := n.live[inv.Owner]
	if held == nil {
		held = map[string]int64{}
		n.live[inv.Owner] = held
	}
	until := int64(inv.Ts) + lb.NonceWindowMs
	held[inv.Nonce] = until
	heap.Push(&n.ends, nonceEnd{inv.Owner, inv.Nonce, until})
	return ""
}

func (n *nonces) codeLocked(inv lb.Invoke, now int64) string {
	n.sweepLocked(now)
	held := n.live[inv.Owner]
	if _, seen := held[inv.Nonce]; seen {
		return "replay"
	}
	if len(held) >= lb.MaxNonces {
		return "nonce_cache_full"
	}
	return ""
}

// sweepLocked lets go of every nonce kept through an instant before now.
func (n *nonces) sweepLocked(now int64) {
	for len(n.ends) > 0 && n.ends[0].until < now {
		e := heap.Pop(&n.ends).(nonceEnd)
		held := n.live[e.owner]
		if held[e.nonce] == e.until {
			delete(held, e.nonce)
			if len(held) == 0 {
				delete(n.live, e.owner)
			}
		}
	}
}

// size is how many nonces are live, of every version.
func (n *nonces) size() int {
	n.mu.Lock()
	defer n.mu.Unlock()
	return len(n.ends)
}
