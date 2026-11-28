// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"sync"
)

// Count is the runtime's one answering count (Locus.Output's answering half,
// for the runtime role): every byte the service holds to answer or send a
// runner is asked for here before it is made, and given back once it is
// gone. Its bound is the runtime role's answering figure
// (locusroles.Runtime.Memory.Answering).
//
// An ask is granted in arrival order while the count has room: an ask waits
// while any ask before it waits, so a small ask never overtakes a large one
// that came first. An ask larger than the bound can never be granted and is
// refused at once. An ask whose context ends before its room came is refused
// and holds nothing. A grant is its holder's until Return, which every
// holder makes on each of its exit paths: nothing here frees a grant for a
// timeout, a refusal or a lost connection.
//
// The count holds no I/O and waits on nothing while its lock is held, so it
// is a lock rather than an owner of its own.
type Count struct {
	bound int64

	mu    sync.Mutex
	held  int64
	queue []*countAsk
}

// Grant is room the count gave; Return gives it back.
type Grant struct {
	c     *Count
	bytes int64
	once  sync.Once
}

type countAsk struct {
	bytes   int64
	granted chan *Grant // buffered 1: the grant, once given
}

// NewCount is a count of bound bytes.
func NewCount(bound int64) *Count { return &Count{bound: bound} }

// Bound is the count's bound.
func (c *Count) Bound() int64 { return c.bound }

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
	if bytes <= 0 {
		return nil, true
	}
	if bytes > c.bound {
		return nil, false
	}
	a := &countAsk{bytes: bytes, granted: make(chan *Grant, 1)}
	c.mu.Lock()
	c.queue = append(c.queue, a)
	c.pumpLocked()
	c.mu.Unlock()
	select {
	case g := <-a.granted:
		return g, true
	case <-ctx.Done():
	}
	c.mu.Lock()
	for i, w := range c.queue {
		if w == a {
			c.queue = append(c.queue[:i], c.queue[i+1:]...)
			c.pumpLocked()
			c.mu.Unlock()
			return nil, false
		}
	}
	c.mu.Unlock()
	// Granted as ctx ended: the room was given, and goes back.
	(<-a.granted).Return()
	return nil, false
}

// pumpLocked grants the queue's head while it fits.
func (c *Count) pumpLocked() {
	for len(c.queue) > 0 && c.held+c.queue[0].bytes <= c.bound {
		a := c.queue[0]
		c.queue[0] = nil
		c.queue = c.queue[1:]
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
