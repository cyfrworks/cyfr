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

// asks is the room that what is asked has in the service, of every home together
// (Prima.LocusRoles' runtime bodies): a frame of a runner's from when it begins to come
// until its request was sent on, and what admits a child, where that is long, until it was
// read; and a question of a home's own from before it is read until it is answered. What a
// home and its runs ask has its share of it at most. One waits behind those that are moving
// alone. What stood still for standsStill while another waits for the same room gives way,
// whoever's it is: a home that takes none of its calls, or sends no more of an admission or
// a question, a server that takes none of a request, a runner in the middle of a frame.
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

// newAsks is the room there is for all of a service's runners.
func newAsks() *asks {
	bound, share := int64(*locusroles.Runtime.Memory.Bodies), int64(*locusroles.Runtime.Memory.BodiesShare)
	return &asks{count: count.Shared(bound, share), bound: bound, share: share, still: standsStill, held: map[*request]bool{}}
}

// longest is the longest frame there is room for: its text, and its body out of it.
func (a *asks) longest() int { return int(a.share / 2) }

// holds is what a frame of n bytes holds at the most: its text, its body, and what
// the relay reads of that.
func (a *asks) holds(n int) int64 { return min(3*int64(n), a.share) }

// questionHolds is what a question of n bytes holds at the most: its text, what is read
// of it and the line a runner is handed it in, and what serves it.
func (a *asks) questionHolds(n int) int64 { return min(3*int64(n)+questionBeside, a.share) }

// take waits for bytes of the room for what home or a run of its asks, or answers false
// where ctx ends first.
func (a *asks) take(ctx context.Context, home string, bytes int64, ends func(*request)) (*request, bool) {
	waits, granted := context.WithCancel(ctx)
	defer granted()
	go a.presses(waits, home, bytes)
	g, ok := a.count.AskOf(ctx, home, bytes)
	if !ok {
		return nil, false
	}
	r := &request{of: a, grant: g, home: home, bytes: bytes, moved: time.Now(), ends: ends}
	a.mu.Lock()
	defer a.mu.Unlock()
	a.held[r] = true
	return r, true
}

// presses has what stands still give way, the longest first, for as long as ctx lasts
// and bytes of home's find no room: of the home's own where its share is what it
// lacks, and else of anybody's.
func (a *asks) presses(ctx context.Context, home string, bytes int64) {
	tick := time.NewTicker(a.still / 20)
	defer tick.Stop()
	for {
		select {
		case <-tick.C:
		case <-ctx.Done():
			return
		}
		if still, ends := a.gives(home, bytes); ends != nil {
			ends(still)
		}
	}
}

// gives is what gives way to bytes of home's now, and what ends it, or nil.
func (a *asks) gives(home string, bytes int64) (*request, func(*request)) {
	a.mu.Lock()
	defer a.mu.Unlock()
	all, own := bytes, bytes
	for r := range a.held {
		if all += r.bytes; r.home == home {
			own += r.bytes
		}
	}
	if all <= a.bound && own <= a.share {
		return nil, nil
	}
	var first *request
	for r := range a.held {
		if r.ends != nil && (own <= a.share || r.home == home) && (first == nil || r.moved.Before(first.moved)) {
			first = r
		}
	}
	if first == nil || time.Since(first.moved) < a.still {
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

// passes is another that has its room from here on, whose gone gives it back: r's gives
// back nothing.
func (r *request) passes() *request {
	if r == nil {
		return nil
	}
	r.of.mu.Lock()
	defer r.of.mu.Unlock()
	if !r.of.held[r] {
		return nil
	}
	next := *r
	delete(r.of.held, r)
	r.of.held[&next] = true
	return &next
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
