// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package count is a role's one answering count: the bytes a role's
// service holds to answer its clients, asked for before they are made and
// given back once they are gone. Each role makes its own from its own
// figure (package locusroles).
package count

import (
	"context"
	"sync"
)

// Count is a role's one answering count: every byte its service holds to
// answer is asked for here before it is made, and given back once it is
// gone. Its bound is the role's answering figure (locusroles.Runtime's or
// locusroles.Builds' Memory.Answering).
//
// An ask is granted in arrival order while the count has room: an ask waits
// while any ask before it waits, so a small ask never overtakes a large one
// that came first. An ask may leave room (AskLeaving): it is granted only
// while the count keeps that much free beside it, and it waits in a queue of
// its own, served only while no plain ask waits, and a plain ask that fits
// is granted ahead of it. So the asks that leave room never hold, nor stand
// ahead of, the room they leave for the others. An ask larger than the
// bound, with what it leaves, can never be granted and is refused at once.
// An ask whose context has ended is granted only if it fits at once; one
// whose context ends before its room came is refused and holds nothing. A
// grant is its holder's until Return, which every holder makes on each of
// its exit paths: nothing here frees a grant for a timeout, a refusal or a
// lost connection.
//
// The count holds no I/O and waits on nothing while its lock is held, so it
// is a lock rather than an owner of its own.
type Count struct {
	bound int64

	mu      sync.Mutex
	held    int64
	queue   []*countAsk // the plain asks
	leaving []*countAsk // the asks that leave room
}

// Grant is room the count gave; Return gives it back.
type Grant struct {
	c     *Count
	bytes int64
	once  sync.Once
}

type countAsk struct {
	bytes   int64
	leave   int64
	granted chan *Grant // buffered 1: the grant, once given
}

// New is a count of bound bytes.
func New(bound int64) *Count { return &Count{bound: bound} }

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
	return c.ask(ctx, bytes, 0)
}

// AskLeaving is Ask for an ask that waits on something outside the count
// (a runner's credit, an upstream) before it gives its room back: granted
// only while leave bytes stay free beside it, behind every plain ask that
// waits.
func (c *Count) AskLeaving(ctx context.Context, bytes, leave int64) (*Grant, bool) {
	return c.ask(ctx, bytes, leave)
}

func (c *Count) ask(ctx context.Context, bytes, leave int64) (*Grant, bool) {
	if bytes <= 0 {
		return nil, true
	}
	if bytes+leave > c.bound {
		return nil, false
	}
	a := &countAsk{bytes: bytes, leave: leave, granted: make(chan *Grant, 1)}
	c.mu.Lock()
	if leave == 0 {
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
		for i, w := range *queue {
			if w == a {
				*queue = append((*queue)[:i], (*queue)[i+1:]...)
				c.pumpLocked()
				return true
			}
		}
	}
	return false
}

// pumpLocked grants the plain queue's head while it fits; once no plain ask
// waits, the head of those that leave room, while it fits with what it
// leaves.
func (c *Count) pumpLocked() {
	for {
		var queue *[]*countAsk
		switch {
		case len(c.queue) > 0:
			queue = &c.queue
		case len(c.leaving) > 0:
			queue = &c.leaving
		default:
			return
		}
		a := (*queue)[0]
		if c.held+a.bytes+a.leave > c.bound {
			return
		}
		(*queue)[0] = nil
		*queue = (*queue)[1:]
		c.held += a.bytes
		a.granted <- &Grant{c: c, bytes: a.bytes}
	}
}

// Return gives the grant's room back, once; a nil grant has none.
func (g *Grant) Return() {
	if g == nil {
		return
	}
	g.once.Do(func() {
		g.c.mu.Lock()
		g.c.held -= g.bytes
		g.c.pumpLocked()
		g.c.mu.Unlock()
	})
}
