// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"container/heap"
	"sync"

	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// nonces are the nonces the session messages and closes of each owner
// version of one home carried (Prima's text, "Nonces"): one seen at that
// version within its window is replay, and a version holding lb.MaxNonces
// live nonces refuses another nonce_cache_full, as does a home holding
// maxHomeNonces over all its versions, which it may name as many of as it likes.
// A version's nonces outlive its owner, since a close asks nothing of its
// owner's standing.
//
// One instant judges a request: the one it came at or, where one that came
// later was judged before it, that one's. At it admit, under the nonces'
// lock, judges the header (its window, its key, its boot, its owner's
// standing), lets go of every nonce past its end and looks its nonce up. So
// the instants that judge headers and let nonces go only rise, in the order
// of the lock, and no request finds a nonce gone while its own header
// stands within the window, even where the machine's clock steps back. A
// header that passes has its nonce claimed at once: a claim is the nonce's
// record, and a request refused later (its body past its bound or not the
// one signed, its owner no longer standing) withdraws its own, so of two
// requests carrying one nonce together exactly one is answered, and a nonce
// is spent only by a request answered.
//
// What bounds the whole: a nonce is kept only through its header's ts plus
// lb.NonceWindowMs (at that last millisecond it is still replay), and a
// header verifies only while its ts is within lb.WindowMs of the clock, so
// every nonce is let go at most two windows after it was claimed, and at
// most maxHomeNonces are live at once, lb.MaxNonces of one version. Every
// admission lets go of each nonce past its end first, oldest end first, whatever
// its version.
type nonces struct {
	mu   sync.Mutex
	live map[lb.Owner]map[string]struct{} // each version's live nonces
	ends nonceEnds
	at   int64 // the highest instant a request came at: a clock that steps back judges none before it
}

// nonceRec is one nonce claimed: kept through until, unless withdrawn.
type nonceRec struct {
	owner lb.Owner
	nonce string
	until int64
	index int // position in the expiry heap, or -1 after removal
}

// nonceEnds is a heap of the nonces claimed, by the instant each is kept
// through.
type nonceEnds []*nonceRec

func (h nonceEnds) Len() int           { return len(h) }
func (h nonceEnds) Less(i, j int) bool { return h[i].until < h[j].until }
func (h nonceEnds) Swap(i, j int) {
	h[i], h[j] = h[j], h[i]
	h[i].index, h[j].index = i, j
}
func (h *nonceEnds) Push(x any) {
	rec := x.(*nonceRec)
	rec.index = len(*h)
	*h = append(*h, rec)
}
func (h *nonceEnds) Pop() any {
	last := len(*h) - 1
	rec := (*h)[last]
	rec.index = -1
	(*h)[last] = nil
	*h = (*h)[:last]
	return rec
}

func newNonces() *nonces { return &nonces{live: map[lb.Owner]map[string]struct{}{}} }

// admit judges a request that came at now at one instant, never before one
// judged already: judge answers the header's invoke and its refusal at that
// instant, and a header it passes has its nonce looked up at the same instant,
// refused replay or nonce_cache_full, else claimed. The claim is answered for a
// later withdraw.
func (n *nonces) admit(now int64, judge func(now int64) (lb.Invoke, string)) (lb.Invoke, *nonceRec, string) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.at = max(n.at, now)
	at := n.at
	inv, code := judge(at)
	if code != "" {
		return inv, nil, code
	}
	n.sweepLocked(at)
	held := n.live[inv.Owner]
	if _, seen := held[inv.Nonce]; seen {
		return inv, nil, "replay"
	}
	if len(held) >= lb.MaxNonces || n.ends.Len() >= maxHomeNonces {
		return inv, nil, "nonce_cache_full"
	}
	if held == nil {
		held = map[string]struct{}{}
		n.live[inv.Owner] = held
	}
	rec := &nonceRec{owner: inv.Owner, nonce: inv.Nonce, until: int64(inv.Ts) + lb.NonceWindowMs}
	held[inv.Nonce] = struct{}{}
	heap.Push(&n.ends, rec)
	return inv, rec, ""
}

// withdraw lets go of a claim whose request was refused after it.
func (n *nonces) withdraw(rec *nonceRec) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.forgetLocked(rec)
}

func (n *nonces) forgetLocked(rec *nonceRec) {
	if rec.index < 0 {
		return
	}
	heap.Remove(&n.ends, rec.index)
	held := n.live[rec.owner]
	delete(held, rec.nonce)
	if len(held) == 0 {
		delete(n.live, rec.owner)
	}
}

// sweepLocked lets go of every nonce kept through an instant before now.
func (n *nonces) sweepLocked(now int64) {
	for len(n.ends) > 0 && n.ends[0].until < now {
		n.forgetLocked(n.ends[0])
	}
}

// size is how many nonces are live, of every version.
func (n *nonces) size() int {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.ends.Len()
}
