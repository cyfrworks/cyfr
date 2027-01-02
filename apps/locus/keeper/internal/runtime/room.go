// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
)

// asks is the room that what is on its way has in the service, of every home
// together (locus_roles.json's runtime bodies): a frame of a runner's from
// when it begins to come until its request was sent on; what admits a child,
// where that is long, until it was read; and a question of a home's own while
// it comes. What a home and its runs ask has its share of it at most. One
// waits behind those that are moving alone: what stood still for standsStill
// gives way to it, a home that takes none of its calls, or sends no more of an
// admission or a question, a server that takes none of a request, a runner in
// the middle of a frame. It is the asking home's own that does, or that of one
// which has more than an even part of the room (gives).
type asks struct {
	count        *count.Count
	bound, share int64
	still        time.Duration

	mu   sync.Mutex
	held map[*request]bool
}

// request is what one frame or question holds of the room, or nil for one so short that
// it has none: a frame of at most smallRequest, which every call and fetch may have
// beside it, and a question the stream carries unasked.
type request struct {
	of    *asks
	grant *count.Grant
	home  string
	bytes int64
	moved time.Time
	// ends ends what it is a request of, which gives its room back.
	ends func(*request)
}

const (
	// smallRequest is the longest frame that has no room of its own.
	smallRequest = 4 << 10
	// questionBeside is what a question holds beside its text: its goroutine, and an
	// assignment as it is read.
	questionBeside = 16 << 10
	// standsStill is how long a request may stand still that others wait for.
	standsStill = 5 * time.Second
)

// newAsks is the room there is for all of a service's homes.
func newAsks() *asks {
	return roomOf(int64(*locusroles.Runtime.Memory.Bodies), int64(*locusroles.Runtime.Memory.BodiesShare), standsStill)
}

// roomOf is a room of bound for all homes and share for each, where what stood still for so
// long gives way.
func roomOf(bound, share int64, still time.Duration) *asks {
	return &asks{count: count.Shared(bound, share), bound: bound, share: share, still: still, held: map[*request]bool{}}
}

// longest is the longest frame there is room for: its text, and its body out of it.
func (a *asks) longest() int { return int(a.share / 2) }

// holds is what a frame of n bytes holds at the most: its text, its body, and what
// the relay reads of that.
func (a *asks) holds(n int) int64 { return min(3*int64(n), a.share) }

// questionHolds is what a question of n bytes holds at the most as it comes: its text and
// what is read of it, and what serves it.
func (a *asks) questionHolds(n int) int64 { return min(3*int64(n)+questionBeside, a.share) }

// now is bytes of the room for what home or a run of its asks, or nil where there is none
// to be had at once.
func (a *asks) now(home string, bytes int64, ends func(*request)) *request {
	over, cancel := context.WithCancel(context.Background())
	cancel()
	g, ok := a.count.AskOf(over, home, bytes)
	if !ok {
		return nil
	}
	return a.has(&request{of: a, home: home, bytes: bytes, ends: ends}, g)
}

// take waits for bytes of the room for what home or a run of its asks, or answers false
// where ctx ends first.
func (a *asks) take(ctx context.Context, home string, bytes int64, ends func(*request)) (*request, bool) {
	r := &request{of: a, home: home, bytes: bytes, ends: ends}
	waits, granted := context.WithCancel(ctx)
	defer granted()
	go a.presses(waits, r)
	g, ok := a.count.AskOf(ctx, home, bytes)
	if !ok {
		return nil, false
	}
	granted()
	return a.has(r, g), true
}

func (a *asks) has(r *request, g *count.Grant) *request {
	a.mu.Lock()
	defer a.mu.Unlock()
	r.grant, r.moved = g, time.Now()
	a.held[r] = true
	return r
}

// presses has what may give way to what waits do so, for as long as ctx lasts and it
// finds no room.
func (a *asks) presses(ctx context.Context, waits *request) {
	tick := time.NewTicker(a.still / 20)
	defer tick.Stop()
	for {
		select {
		case <-tick.C:
		case <-ctx.Done():
			return
		}
		if still, ends := a.gives(waits); ends != nil {
			ends(still)
		}
	}
}

// gives is what gives way to what waits now, and what ends it, or nil: of what stood
// still, the longest there of its own home's, or, where all homes' together lack the room,
// of a home's that has more than an even part of it.
func (a *asks) gives(waits *request) (*request, func(*request)) {
	a.mu.Lock()
	defer a.mu.Unlock()
	all, of := waits.bytes, map[string]int64{waits.home: waits.bytes}
	for r := range a.held {
		all += r.bytes
		of[r.home] += r.bytes
	}
	own := of[waits.home]
	if all <= a.bound && own <= a.share {
		return nil, nil
	}
	var first *request
	for r := range a.held {
		may := r.home == waits.home || own <= a.share && of[r.home] > a.bound/int64(len(of))
		if may && r.ends != nil && time.Since(r.moved) >= a.still && (first == nil || r.moved.Before(first.moved)) {
			first = r
		}
	}
	if first == nil {
		return nil, nil
	}
	ends := first.ends
	first.ends = nil
	return first, ends
}

// goes says that some of it went on, and ends what ends it from here on, where that is
// not nil.
func (r *request) goes(ends func(*request)) {
	if r == nil {
		return
	}
	r.of.mu.Lock()
	defer r.of.mu.Unlock()
	r.moved = time.Now()
	if ends != nil {
		r.ends = ends
	}
}

// stays says that it is all there: it waits for nobody who sends or takes it, and gives
// way to nothing.
func (r *request) stays() {
	if r == nil {
		return
	}
	r.of.mu.Lock()
	defer r.of.mu.Unlock()
	r.ends = nil
}

// keeps gives back all of its room but bytes: the rest of what it held is gone.
func (r *request) keeps(bytes int) {
	if r == nil {
		return
	}
	r.of.mu.Lock()
	defer r.of.mu.Unlock()
	if r.of.held[r] && int64(bytes) < r.bytes {
		r.bytes = int64(bytes)
		r.grant.Keep(r.bytes)
	}
}

// gone gives its room back: it was sent, or never will be.
func (r *request) gone() {
	if r == nil {
		return
	}
	r.of.mu.Lock()
	defer r.of.mu.Unlock()
	if r.of.held[r] {
		delete(r.of.held, r)
		r.grant.Return()
	}
}
