// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package guard

import (
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// places are the connections every route's listener may pass at once
// (maxGuarded), each held for whoever its route is of: a person of a home.
//
// Nobody has a share set aside, so whoever is alone may have them all. Once
// all are taken, one is made free for whoever comes with fewer: by the home
// that holds most, where that is still no fewer than the comer's own would
// then hold, or else, within the comer's home, by the person who does. Of
// that person's connections the one goes that has passed nothing for longest.
// So a home, and a person beside others of theirs, always comes to as many as
// any other holds, and no one is kept out by connections that others leave
// open.
type places struct {
	most int
	mu   sync.Mutex
	held map[*held]bool
}

// held is one connection's place.
type held struct {
	home, person string
	// passed is when a byte last went through the connection, either way and
	// its handshake among them, or when it came: in nanoseconds since began.
	passed atomic.Int64
	// end resets the connection, whose place is another's by then.
	end func()
}

func newPlaces(most int) *places { return &places{most: most, held: map[*held]bool{}} }

// began is what passed is counted from, which the clock being set moves not.
var began = time.Now()

// moves is the word that something went through the connection.
func (h *held) moves() { h.passed.Store(int64(time.Since(began))) }

// whoseOf is the home and the person that whose names, `<home>/<person>` as the
// keeper calls an athanor. In a person's VM, whose keeper knows no home, it is
// the person alone.
func whoseOf(whose string) (home, person string) {
	home, _, is := strings.Cut(whose, "/")
	if !is {
		home = ""
	}
	return home, whose
}

// take is a place for a connection of whose, which end resets once the place is
// given to another; nil where whose already holds as many as anybody.
func (p *places) take(whose string, end func()) *held {
	h := &held{end: end}
	h.home, h.person = whoseOf(whose)
	h.moves()
	p.mu.Lock()
	var gone *held
	if len(p.held) >= p.most {
		if gone = p.yieldsLocked(h); gone == nil {
			p.mu.Unlock()
			return nil
		}
		delete(p.held, gone)
	}
	p.held[h] = true
	p.mu.Unlock()
	if gone != nil {
		gone.end()
	}
	return h
}

// leave gives h's place back; one that was given to another is not h's.
func (p *places) leave(h *held) {
	p.mu.Lock()
	defer p.mu.Unlock()
	delete(p.held, h)
}

// yieldsLocked is the connection that goes for h: of the home that holds most,
// or of h's own; nil for none.
func (p *places) yieldsLocked(h *held) *held {
	homes, persons := map[string]int{}, map[string]int{}
	for one := range p.held {
		homes[one.home]++
		persons[one.person]++
	}
	most := h.home
	for home, holds := range homes {
		if holds > homes[most] {
			most = home
		}
	}
	// One that holds one more than the comer would only change places with it.
	if homes[most] <= homes[h.home]+1 {
		most = h.home
	}
	from := ""
	for one := range p.held {
		if one.home == most && (from == "" || persons[one.person] > persons[from]) {
			from = one.person
		}
	}
	if from == "" || most == h.home && persons[from] <= persons[h.person]+1 {
		return nil
	}
	var idlest *held
	for one := range p.held {
		if one.person == from && (idlest == nil || one.passed.Load() < idlest.passed.Load()) {
			idlest = one
		}
	}
	return idlest
}

// count is how many places are taken.
func (p *places) count() int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.held)
}
