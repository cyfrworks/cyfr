// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package count is a bound of a role's on bytes it holds for its clients,
// asked for before they are made or read and given back once they are gone:
// what it answers with, and what its homes' requests say. Each role makes its
// own from its own figures (package locusroles).
package count

import (
	"context"
	"slices"
	"sync"
)

// Count is one such bound: every byte the role's service holds of its kind is
// asked for here before it is there, and given back once it is gone.
//
// An ask is granted in arrival order while the count has room: an ask waits
// while any ask before it waits, so a small ask never overtakes a large one
// that came first. An ask of a home (AskOf) is granted only while that home's
// grants, with it, stay within a home's share of the bound. One that waits for
// that alone holds up the asks of its own home behind it and no other: a home
// at its share takes neither the room beside it nor anyone's turn. An ask of
// no home (Ask) has the bound alone.
//
// An ask may leave room (AskLeaving): it is granted only while the count keeps
// that much free beside it, and it waits in a queue of its own, served only
// while no plain ask waits for the count's room, and a plain ask that fits is
// granted ahead of it. So the asks that leave room never hold, nor stand ahead
// of, the room they leave for the others. An ask larger than the bound, with
// what it leaves, or than its home's share can never be granted and is refused
// at once. An ask whose context has ended is granted only if it fits at once;
// one whose context ends before its room came is refused and holds nothing. A
// grant is its holder's until Return, which every holder makes on each of
// its exit paths: nothing here frees a grant for a timeout, a refusal or a
// lost connection.
//
// The count holds no I/O and waits on nothing while its lock is held, so it
// is a lock rather than an owner of its own.
type Count struct {
	bound, share int64

	mu      sync.Mutex
	held    int64
	homes   map[string]int64 // what each home's grants hold, a home's that hold something
	queue   []*countAsk      // the plain asks
	leaving []*countAsk      // the asks that leave room
}

// Grant is room the count gave; Return gives it back.
type Grant struct {
	c     *Count
	home  string
	bytes int64
	once  sync.Once
}

type countAsk struct {
	home    string // whose it is, "" for no home's
	bytes   int64
	leave   int64
	granted chan *Grant // buffered 1: the grant, once given
}

// New is a count of bound bytes, all of which one home's grants may hold.
func New(bound int64) *Count { return Shared(bound, bound) }

// Shared is a count of bound bytes, of which one home's grants together hold at
// most share.
func Shared(bound, share int64) *Count {
	return &Count{bound: bound, share: share, homes: map[string]int64{}}
}

// Share is the most one home's grants hold together, and so the most one ask of
// a home's may be for.
func (c *Count) Share() int64 { return c.share }

// Held is what the count's grants hold now.
func (c *Count) Held() int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.held
}

// Ask waits for bytes of room until ctx ends, and answers its grant, or
// false when none came: bytes past the bound at once, or ctx ending first.
// An ask of no bytes is granted nothing at once, and its nil grant's Return
// does nothing.
func (c *Count) Ask(ctx context.Context, bytes int64) (*Grant, bool) {
	return c.ask(ctx, &countAsk{bytes: bytes})
}

// AskOf is Ask for home, within its share.
func (c *Count) AskOf(ctx context.Context, home string, bytes int64) (*Grant, bool) {
	return c.ask(ctx, &countAsk{home: home, bytes: bytes})
}

// AskLeaving is Ask for an ask that waits on something outside the count
// (a runner's credit, an upstream) before it gives its room back: granted
// only while leave bytes stay free beside it, behind every plain ask that
// waits.
func (c *Count) AskLeaving(ctx context.Context, bytes, leave int64) (*Grant, bool) {
	return c.ask(ctx, &countAsk{bytes: bytes, leave: leave})
}

func (c *Count) ask(ctx context.Context, a *countAsk) (*Grant, bool) {
	if a.bytes <= 0 {
		return nil, true
	}
	if a.bytes+a.leave > c.bound || a.home != "" && a.bytes > c.share {
		return nil, false
	}
	a.granted = make(chan *Grant, 1)
	c.mu.Lock()
	if a.leave == 0 {
		c.queue = append(c.queue, a)
	} else {
		c.leaving = append(c.leaving, a)
	}
	c.pumpLocked()
	select {
	case g := <-a.granted:
		c.mu.Unlock()
		return g, true
	default:
	}
	if ctx.Err() != nil {
		c.dropLocked(a)
		c.mu.Unlock()
		return nil, false
	}
	c.mu.Unlock()
	select {
	case g := <-a.granted:
		return g, true
	case <-ctx.Done():
	}
	c.mu.Lock()
	if c.dropLocked(a) {
		c.mu.Unlock()
		return nil, false
	}
	c.mu.Unlock()
	// Granted as ctx ended: the room was given, and goes back.
	(<-a.granted).Return()
	return nil, false
}

// dropLocked takes a waiting ask out of its queue, and answers whether it
// still waited.
func (c *Count) dropLocked(a *countAsk) bool {
	for _, queue := range []*[]*countAsk{&c.queue, &c.leaving} {
		if i := slices.Index(*queue, a); i >= 0 {
			*queue = slices.Delete(*queue, i, i+1)
			c.pumpLocked()
			return true
		}
	}
	return false
}

// pumpLocked grants the plain asks what fits, and, where none of them waits for
// the count's own room, those that leave room.
func (c *Count) pumpLocked() {
	if c.grantLocked(&c.queue) {
		c.grantLocked(&c.leaving)
	}
}

// grantLocked grants queue's asks in order while the count has room for each
// with what it leaves, passing over one whose home has no room of its share
// for it, with every ask of that home behind it. It answers whether no ask left
// waits for the count's room.
func (c *Count) grantLocked(queue *[]*countAsk) bool {
	var full map[string]bool // the homes an ask before waits for their share
	waits := (*queue)[:0]
	for i, a := range *queue {
		if a.home != "" && (full[a.home] || c.homes[a.home]+a.bytes > c.share) {
			if full == nil {
				full = map[string]bool{}
			}
			full[a.home] = true
			waits = append(waits, a)
			continue
		}
		if c.held+a.bytes+a.leave > c.bound {
			c.leftLocked(queue, append(waits, (*queue)[i:]...))
			return false
		}
		c.held += a.bytes
		if a.home != "" {
			c.homes[a.home] += a.bytes
		}
		a.granted <- &Grant{c: c, home: a.home, bytes: a.bytes}
	}
	c.leftLocked(queue, waits)
	return true
}

// leftLocked has queue hold waits, which stands at its own beginning, alone.
func (c *Count) leftLocked(queue *[]*countAsk, waits []*countAsk) {
	clear((*queue)[len(waits):])
	*queue = waits
}

// Return gives the grant's room back, once; a nil grant has none.
func (g *Grant) Return() {
	if g == nil {
		return
	}
	g.once.Do(func() {
		g.c.mu.Lock()
		defer g.c.mu.Unlock()
		g.c.held -= g.bytes
		if g.home != "" {
			if g.c.homes[g.home] -= g.bytes; g.c.homes[g.home] == 0 {
				delete(g.c.homes, g.home)
			}
		}
		g.c.pumpLocked()
	})
}
