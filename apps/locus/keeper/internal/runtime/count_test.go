// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"testing"
	"time"
)

// An ask is granted in arrival order while the count has room: a small ask
// that fits waits behind a larger one that came first, and both are granted
// as room is given back.
func TestAnAskIsGrantedInArrivalOrderWhileTheCountHasRoom(t *testing.T) {
	c := NewCount(100)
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
	c := NewCount(100)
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

// waitFor waits for cond, bounded for a loaded host.
func waitFor(t *testing.T, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatal("the condition did not come within 10 s")
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll of a condition only the count's state shows
	}
}
