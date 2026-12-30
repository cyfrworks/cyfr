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
// Room that is held for as long as somebody outside the count takes is not asked
// for but spared (SpareOf): given at once or not at all, never ahead of an ask
// that waits, and only while the count and its home's share both keep what it
// leaves. An ask larger than the bound or than its home's share can never be
// granted and is refused at once. An ask whose context has ended is granted only
// if it fits at once; one whose context ends before its room came is refused and
// holds nothing. A grant is its holder's until Return, which every holder makes on
// each of its exit paths: nothing here frees a grant for a timeout, a refusal or a
// lost connection.
//
// The count holds no I/O and waits on nothing while its lock is held, so it
// is a lock rather than an owner of its own.
type Count struct {
	bound, share int64

	mu    sync.Mutex
	held  int64
	homes map[string]int64      // what each home's grants hold, a home's that hold something
	asks  map[string]*list.List // the asks that wait: of each home, and by "" of none, in the order they came
	came  uint64                // how many asks have waited, for each one's place among them all
	had   map[string]int64      // what each home has had, for as long as any ask waits
	turn  int64                 // what the home had had whose turn was last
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
	granted chan *Grant // buffered 1: the grant, once given

	nth uint64        // its place among all that came
	at  *list.Element // its place among its home's, nil once it waits no more
}

// New is a count of bound bytes, all of which one home's grants may hold.
func New(bound int64) *Count { return Shared(bound, bound) }

// Shared is a count of bound bytes, of which one home's grants together hold at
// most share.
func Shared(bound, share int64) *Count {
	return &Count{bound: bound, share: share, homes: map[string]int64{}, asks: map[string]*list.List{}}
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

// SpareOf is bytes of room for home that its holder keeps for as long as somebody
// outside the count takes, an upstream among them: given at once, or nil. It leaves
// leave bytes free beside it, of the bound and of home's share alike, so that what
// home and the others ask for goes on however long it is held; and it is not given
// while an ask of home's waits, or any ask for the count's own room.
func (c *Count) SpareOf(home string, bytes, leave int64) *Grant {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.asks[home] != nil || c.nextLocked() != nil || c.held+bytes+leave > c.bound || c.homes[home]+bytes+leave > c.share {
		return nil
	}
	return c.giveLocked(home, bytes)
}

func (c *Count) ask(ctx context.Context, a *countAsk) (*Grant, bool) {
	if a.bytes <= 0 {
		return nil, true
	}
	if a.bytes > c.bound || a.home != "" && a.bytes > c.share {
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

// waitLocked has a wait behind those of its home that came before it.
func (c *Count) waitLocked(a *countAsk) {
	if len(c.asks) == 0 {
		c.had, c.turn = maps.Clone(c.homes), 0
	}
	if c.asks[a.home] == nil {
		c.asks[a.home] = list.New()
	}
	c.came++
	a.nth = c.came
	a.at = c.asks[a.home].PushBack(a)
}

// leftLocked has a wait no more.
func (c *Count) leftLocked(a *countAsk) {
	asks := c.asks[a.home]
	if asks.Remove(a.at); asks.Len() == 0 {
		delete(c.asks, a.home)
	}
	a.at = nil
}

// dropLocked has a wait no more that is not to be granted, and answers whether it
// still waited.
func (c *Count) dropLocked(a *countAsk) bool {
	if a.at == nil {
		return false
	}
	c.leftLocked(a)
	c.pumpLocked()
	return true
}

// pumpLocked grants the asks, each in its turn, while the count has room for the
// next.
func (c *Count) pumpLocked() {
	for a := c.nextLocked(); a != nil && c.held+a.bytes <= c.bound; a = c.nextLocked() {
		c.turn = c.hadBy(a.home)
		c.had[a.home] = c.turn + a.bytes
		c.leftLocked(a)
		a.granted <- c.giveLocked(a.home, a.bytes)
	}
}

// nextLocked is the ask whose turn it is, nil where each home's first waits
// for its share alone, or none waits. It is that of the home that has had least:
// what it held when the first of the asks that wait began to, and all it was granted
// since. One that asked for less than the others meanwhile has had no less than the
// home whose turn was last, or it could take every turn until it had caught up. But
// among equals it goes first, and then the one whose ask came first.
func (c *Count) nextLocked() *countAsk {
	var next *countAsk
	for home, asks := range c.asks {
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

// giveLocked is a grant of bytes to home, for which there is room.
func (c *Count) giveLocked(home string, bytes int64) *Grant {
	c.held += bytes
	if home != "" {
		c.homes[home] += bytes
	}
	return &Grant{c: c, home: home, bytes: bytes}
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
