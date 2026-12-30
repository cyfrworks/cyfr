// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"sync"
	"time"
)

// places is a room of the service's for what homes ask, that nobody waits for: what a home
// asks is charged there before it is read, or refused at once. A home has share of its
// bound at most, a quarter. Where all of it is taken, what is there longest of the home
// that has most gives way at once, where that home has more than an even part of it: so no
// homes, however many, leave none for another.
type places struct {
	bound, share int64

	mu   sync.Mutex
	held map[*place]bool
}

// place is what one question has there.
type place struct {
	of    *places
	home  string
	bytes int64
	since time.Time
	// ends ends what it is a place of, as it gives way.
	ends func()
}

func newPlaces(bound int64) *places {
	return &places{bound: bound, share: bound / 4, held: map[*place]bool{}}
}

// take is a place of bytes for home, which ends ends as it gives way; or nil where home
// may have none.
func (p *places) take(home string, bytes int64, ends func()) *place {
	taken := &place{of: p, home: home, bytes: bytes, since: time.Now(), ends: ends}
	gone, ok := p.takes(taken)
	for _, ends := range gone {
		ends()
	}
	if !ok {
		return nil
	}
	return taken
}

// takes gives it its place, and answers what ends each that gave way to it.
func (p *places) takes(it *place) (gone []func(), ok bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	all, of := it.bytes, map[string]int64{it.home: it.bytes}
	for other := range p.held {
		all += other.bytes
		of[other.home] += other.bytes
	}
	if of[it.home] > p.share {
		return nil, false
	}
	for all > p.bound {
		var first *place
		for other := range p.held {
			has := of[other.home]
			if other.home == it.home || has <= p.bound/int64(len(of)) {
				continue
			}
			if first == nil || has > of[first.home] || has == of[first.home] && other.since.Before(first.since) {
				first = other
			}
		}
		if first == nil {
			return gone, false
		}
		delete(p.held, first)
		all -= first.bytes
		of[first.home] -= first.bytes
		gone = append(gone, first.ends)
	}
	p.held[it] = true
	return gone, true
}

// gone gives it back.
func (it *place) gone() {
	if it == nil {
		return
	}
	it.of.mu.Lock()
	defer it.of.mu.Unlock()
	delete(it.of.held, it)
}

// all is how much of it is taken.
func (p *places) all() (n int64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for it := range p.held {
		n += it.bytes
	}
	return n
}
