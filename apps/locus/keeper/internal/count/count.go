// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package count is a bound of a role's on bytes it holds for its clients,
// asked for before they are made or read and given back once they are gone:
// what it answers with, and what its homes' requests say. Each role makes its
// own from its own figures (package locusroles).
package count

import (
	"cmp"
	"container/list"
	"context"
	"maps"
	"sync"
)

// Count is one such bound: every byte the role's service holds of its kind is
// asked for here before it is there, and given back once it is gone.
//
// The asks of one home (AskOf), or of none (Ask), are granted in the order they
// came: a small one never overtakes a large one that came first. A home's grants
// together stay within a home's share of the bound, so its first ask waits while
// they would pass it, and holds up its own behind it and nobody else's: a home at
// its share takes neither the room beside it nor anyone's turn. An ask of no home
// has the bound alone.
//
// Of the homes whose first ask is within their share, the one that has had least
// has the next turn (nextLocked); the asks of no home are one home's in this. If the
// count has no room yet for the ask whose turn it is, every other waits behind it.
// More than one share together may pass the bound, so homes that hold theirs may
// keep another waiting: for the next that is given back, and never for what they
// have waiting beside, though each holds nothing at the moment that it gives back
// what it had.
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
	homes   map[string]int64      // what each home's grants hold, a home's that hold something
	plain   map[string]*list.List // the plain asks that wait: of each home, and by "" of none, in the order they came
	leaving *list.List            // the asks that leave room, in theirs
	came    uint64                // how many asks have waited, for each one's place among them all
	had     map[string]int64      // what each home has had, for as long as any plain ask waits
	turn    int64                 // what the home had had whose turn was last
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

	nth uint64        // its place among all that came
	in  *list.List    // where it waits, nil once it waits no more
	at  *list.Element // its place there
}

// New is a count of bound bytes, all of which one home's grants may hold.
func New(bound int64) *Count { return Shared(bound, bound) }

// Shared is a count of bound bytes, of which one home's grants together hold at
// most share.
func Shared(bound, share int64) *Count {
	return &Count{bound: bound, share: share, homes: map[string]int64{}, plain: map[string]*list.List{}, leaving: list.New()}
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
	c.waitLocked(a)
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

// waitLocked has a wait behind those it comes after.
func (c *Count) waitLocked(a *countAsk) {
	c.came++
	a.nth, a.in = c.came, c.leaving
	if a.leave == 0 {
		if len(c.plain) == 0 {
			c.had, c.turn = maps.Clone(c.homes), 0
		}
		if a.in = c.plain[a.home]; a.in == nil {
			a.in = list.New()
			c.plain[a.home] = a.in
		}
	}
	a.at = a.in.PushBack(a)
}

// leftLocked has a wait no more.
func (c *Count) leftLocked(a *countAsk) {
	if a.in.Remove(a.at); a.in != c.leaving && a.in.Len() == 0 {
		delete(c.plain, a.home)
	}
	a.in, a.at = nil, nil
}

// dropLocked has a wait no more that is not to be granted, and answers whether it
// still waited.
func (c *Count) dropLocked(a *countAsk) bool {
	if a.in == nil {
		return false
	}
	c.leftLocked(a)
	c.pumpLocked()
	return true
}

// pumpLocked grants the plain asks, each in its turn, while the count has room for
// the next, and, where none of them waits for that room, those that leave some.
func (c *Count) pumpLocked() {
	for a := c.nextLocked(); a != nil; a = c.nextLocked() {
		if !c.grantLocked(a) {
			return
		}
	}
	for c.leaving.Len() > 0 && c.grantLocked(c.leaving.Front().Value.(*countAsk)) {
	}
}

// nextLocked is the plain ask whose turn it is, nil where each home's first waits
// for its share alone, or none waits. It is that of the home that has had least:
// what it held when the first of the asks that wait began to, and all it was granted
// since. One that asked for less than the others meanwhile has had no less than the
// home whose turn was last, or it could take every turn until it had caught up. But
// among equals it goes first, and then the one whose ask came first.
func (c *Count) nextLocked() *countAsk {
	var next *countAsk
	for home, asks := range c.plain {
		a := asks.Front().Value.(*countAsk)
		if home != "" && c.homes[home]+a.bytes > c.share {
			continue
		}
		if next == nil || cmp.Or(cmp.Compare(c.hadBy(home), c.hadBy(next.home)), cmp.Compare(c.had[home], c.had[next.home]), cmp.Compare(a.nth, next.nth)) < 0 {
			next = a
		}
	}
	return next
}

// hadBy is what home is taken to have had.
func (c *Count) hadBy(home string) int64 { return max(c.had[home], c.turn) }

// grantLocked grants a, if the count has room for it with what it leaves.
func (c *Count) grantLocked(a *countAsk) bool {
	if c.held+a.bytes+a.leave > c.bound {
		return false
	}
	if a.leave == 0 {
		c.turn = c.hadBy(a.home)
		c.had[a.home] = c.turn + a.bytes
	}
	c.leftLocked(a)
	c.held += a.bytes
	if a.home != "" {
		c.homes[a.home] += a.bytes
	}
	a.granted <- &Grant{c: c, home: a.home, bytes: a.bytes}
	return true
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
