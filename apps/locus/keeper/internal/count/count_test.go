// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package count

import (
	"context"
	"testing"
	"time"
)

// bounded is a wait sized for a loaded host.
const bounded = 60 * time.Second

// An ask is granted in arrival order while the count has room: a small ask
// that fits waits behind a larger one that came first, and both are granted
// as room is given back.
func TestAnAskIsGrantedInArrivalOrderWhileTheCountHasRoom(t *testing.T) {
	c := New(100)
	first, ok := c.Ask(context.Background(), 80)
	if !ok || c.Held() != 80 {
		t.Fatalf("the first ask: %v, holding %d", ok, c.Held())
	}
	large := make(chan *Grant)
	go func() { g, _ := c.Ask(context.Background(), 60); large <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return len(c.queue) == 1 })
	small := make(chan *Grant)
	go func() { g, _ := c.Ask(context.Background(), 10); small <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return len(c.queue) == 2 })
	select {
	case <-small:
		t.Fatal("an ask that fits was granted ahead of one that came first")
	default:
	}
	first.Return()
	g60, g10 := <-large, <-small
	if g60 == nil || g10 == nil || c.Held() != 70 {
		t.Fatalf("after the return the count holds %d", c.Held())
	}
	g60.Return()
	g10.Return()
	if c.Held() != 0 {
		t.Fatalf("every grant given back leaves %d", c.Held())
	}
}

// An ask past the bound is refused at once; one whose context ends first is
// refused and holds nothing, and lets those behind it on.
func TestAnAskPastTheBoundOrItsContextIsRefusedAndHoldsNothing(t *testing.T) {
	c := New(100)
	if _, ok := c.Ask(context.Background(), 101); ok {
		t.Fatal("an ask past the bound was granted")
	}
	held, _ := c.Ask(context.Background(), 90)
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if g, ok := c.Ask(ctx, 20); ok || g != nil {
		t.Fatal("an ask whose context ended was granted")
	}
	behind := make(chan bool)
	go func() { _, ok := c.Ask(context.Background(), 10); behind <- ok }()
	if !<-behind || c.Held() != 100 {
		t.Fatalf("the ask behind the refused one: holding %d", c.Held())
	}
	held.Return()
	held.Return()
	if c.Held() != 10 {
		t.Fatalf("a grant given back twice leaves %d", c.Held())
	}
	if g, ok := c.Ask(context.Background(), 0); !ok || g != nil {
		t.Fatal("an ask of nothing is granted nothing at once")
	}
	var none *Grant
	none.Return()
}

// An ask that leaves room is granted only while that much stays free
// beside it, behind every ask that leaves none, and one past the bound with
// what it leaves is refused at once.
func TestAnAskThatLeavesRoomIsGrantedOnlyWhileThatMuchStaysFree(t *testing.T) {
	c := New(100)
	if _, ok := c.AskLeaving(context.Background(), 10, 91); ok {
		t.Fatal("an ask past the bound with what it leaves was granted")
	}
	held, _ := c.Ask(context.Background(), 50)
	leaving := make(chan *Grant)
	go func() { g, _ := c.AskLeaving(context.Background(), 30, 30); leaving <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return len(c.leaving) == 1 })
	// A plain ask that fits is granted ahead of it.
	ctx, cancel := context.WithTimeout(context.Background(), bounded)
	defer cancel()
	plain, ok := c.Ask(ctx, 20)
	if !ok || c.Held() != 70 {
		t.Fatalf("a plain ask beside a waiting leaving one: %v, holding %d", ok, c.Held())
	}
	plain.Return()
	select {
	case <-leaving:
		t.Fatal("an ask was granted without the room it leaves free beside it")
	default:
	}
	// A plain ask that waits holds back every leaving one, even one that
	// fits.
	big := make(chan *Grant)
	go func() { g, _ := c.Ask(context.Background(), 60); big <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return len(c.queue) == 1 })
	small := make(chan *Grant)
	go func() { g, _ := c.AskLeaving(context.Background(), 1, 1); small <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return len(c.leaving) == 2 })
	held.Return()
	g60 := granted(t, big)
	select {
	case <-small:
		t.Fatal("a leaving ask was granted while a plain one waited")
	case <-leaving:
		t.Fatal("a leaving ask was granted while a plain one waited")
	default:
	}
	g60.Return()
	g30, g1 := granted(t, leaving), granted(t, small)
	if c.Held() != 31 {
		t.Fatalf("the leaving asks hold %d", c.Held())
	}
	g30.Return()
	g1.Return()
	ended, end := context.WithCancel(context.Background())
	end()
	if g, ok := c.AskLeaving(ended, 10, 10); !ok || g == nil {
		t.Fatal("an ask asked without waiting that fits at once was refused")
	}
}

// granted is the grant an ask waiting on its own goroutine hands back,
// bounded for a loaded host.
func granted(t *testing.T, grants <-chan *Grant) *Grant {
	t.Helper()
	select {
	case g := <-grants:
		return g
	case <-time.After(bounded):
		t.Fatalf("an ask was not granted within %v", bounded)
		return nil
	}
}

// waitFor waits for cond, bounded for a loaded host.
func waitFor(t *testing.T, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(bounded)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("the condition did not come within %v", bounded)
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll of a condition only the count's state shows
	}
}
