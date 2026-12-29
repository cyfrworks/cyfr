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
	waitFor(t, func() bool { return waits(c) == 1 })
	small := make(chan *Grant)
	go func() { g, _ := c.Ask(context.Background(), 10); small <- g }()
	waitFor(t, func() bool { return waits(c) == 2 })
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
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return c.leaving.Len() == 1 })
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
	waitFor(t, func() bool { return waits(c) == 1 })
	small := make(chan *Grant)
	go func() { g, _ := c.AskLeaving(context.Background(), 1, 1); small <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return c.leaving.Len() == 2 })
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

// waits is how many plain asks wait, of every home and of none.
func waits(c *Count) (n int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, asks := range c.plain {
		n += asks.Len()
	}
	return n
}

// waiting is an ask that waits on a goroutine of its own, in the queue once this
// answers: its grant comes on the channel.
func waiting(t *testing.T, c *Count, home string, bytes int64) <-chan *Grant {
	t.Helper()
	before := waits(c)
	grants := make(chan *Grant, 1)
	go func() { g, _ := c.AskOf(context.Background(), home, bytes); grants <- g }()
	waitFor(t, func() bool { return waits(c) == before+1 })
	return grants
}

func notYet(t *testing.T, what string, grants <-chan *Grant) {
	t.Helper()
	select {
	case <-grants:
		t.Fatalf("%s was granted", what)
	default:
	}
}

// One home's grants together never pass its share. An ask of its that waits for
// that alone holds up the asks of its own behind it, in their order, and no
// other home's, whatever came first; and an ask past a share is refused at once.
func TestAHomeAtItsShareHoldsUpNobodyElse(t *testing.T) {
	c := Shared(100, 40)
	if c.Share() != 40 {
		t.Fatalf("a home's share is %d", c.Share())
	}
	if _, ok := c.AskOf(context.Background(), "a", 41); ok {
		t.Fatal("an ask past its home's share was granted")
	}
	first, ok := c.AskOf(context.Background(), "a", 30)
	if !ok {
		t.Fatal("an ask within its home's share was not granted")
	}
	large, small := waiting(t, c, "a", 20), waiting(t, c, "a", 5)
	ctx, cancel := context.WithTimeout(context.Background(), bounded)
	defer cancel()
	other, ok := c.AskOf(ctx, "b", 40)
	if !ok || c.Held() != 70 {
		t.Fatalf("another home's ask beside a home at its share: %v, holding %d", ok, c.Held())
	}
	nobodys, ok := c.Ask(ctx, 30)
	if !ok || c.Held() != 100 {
		t.Fatalf("an ask of no home's beside a home at its share: %v, holding %d", ok, c.Held())
	}
	notYet(t, "an ask past its home's share", large)
	notYet(t, "an ask behind one of its own home's", small)
	first.Return()
	granted(t, large).Return()
	granted(t, small).Return()
	other.Return()
	nobodys.Return()
	if c.Held() != 0 || len(c.homes) != 0 {
		t.Fatalf("every grant given back leaves %d, of %v", c.Held(), c.homes)
	}
}

// Homes that hold their shares and have as much waiting again, many times over,
// keep a home that has had nothing waiting for what is given back next, and for
// nothing that they have waiting.
func TestAHomeThatHasHadLeastHasTheNextTurn(t *testing.T) {
	c := Shared(100, 40)
	held := map[string]*Grant{}
	for home, bytes := range map[string]int64{"a": 40, "b": 40, "c": 20} {
		held[home], _ = c.AskOf(context.Background(), home, bytes)
	}
	type ask struct {
		home   string
		grants <-chan *Grant
	}
	var backlog []ask
	for range 50 {
		for _, home := range []string{"a", "b", "c"} {
			backlog = append(backlog, ask{home, waiting(t, c, home, 20)})
		}
	}
	victim, next := waiting(t, c, "victim", 30), waiting(t, c, "victim", 5)
	// What is given back first is too little for it, and is nobody else's meanwhile.
	held["c"].Return()
	if waits(c) != len(backlog)+2 {
		t.Fatal("an ask was granted ahead of one of a home that has had nothing")
	}
	held["a"].Return()
	first := granted(t, victim)
	its := granted(t, next)
	first.Return()
	its.Return()
	held["b"].Return()
	// All that waited is granted in the end.
	for _, it := range backlog {
		granted(t, it.grants).Return()
	}
	if c.Held() != 0 || len(c.homes) != 0 || len(c.plain) != 0 {
		t.Fatalf("every grant given back leaves %d, of %v, with %d homes waiting", c.Held(), c.homes, len(c.plain))
	}
}

// Two homes that hold all there is, and ask for a whole share again before they give
// theirs back, hold nothing at the moment that they do. Another, which holds a
// little all the while, is served by the next that is given back, each time it asks.
func TestHomesThatTakeTheirSharesAgainKeepNobodyWaitingLonger(t *testing.T) {
	const share = 1000
	c := Shared(2*share, share)
	poll, _ := c.AskOf(context.Background(), "victim", 1)
	last, _ := c.AskOf(context.Background(), "victim", 1)
	taken, again := map[string]*Grant{}, map[string]<-chan *Grant{}
	for _, home := range []string{"a", "b"} {
		taken[home], _ = c.AskOf(context.Background(), home, share-1)
	}
	for _, home := range []string{"a", "b"} {
		again[home] = waiting(t, c, home, share-1)
	}
	for round := range 20 {
		if c.Held() != 2*share {
			t.Fatalf("round %d begins with %d held", round, c.Held())
		}
		home := []string{"a", "b"}[round%2]
		its := waiting(t, c, "victim", 1)
		more := waiting(t, c, home, share-1) // beside what it has waiting already
		taken[home].Return()
		next := granted(t, its)
		last.Return()
		last = next
		// What is left is the home's again: it is lost to nobody.
		taken[home], again[home] = granted(t, again[home]), more
	}
	poll.Return()
	last.Return()
	for home, g := range taken {
		g.Return()
		granted(t, again[home]).Return()
	}
	if c.Held() != 0 || waits(c) != 0 {
		t.Fatalf("every grant given back leaves %d, and %d wait", c.Held(), waits(c))
	}
}

// Of homes that have had as much the first that came has the turn. Where the count
// has no room for its ask yet, it holds up whoever comes after.
func TestAnAskThatWaitsForTheCountsRoomKeepsItsTurnWhoeverIsBehind(t *testing.T) {
	c := Shared(100, 60)
	held, _ := c.AskOf(context.Background(), "a", 60)
	other, _ := c.AskOf(context.Background(), "b", 40)
	of, behind := waiting(t, c, "a", 50), waiting(t, c, "b", 20)
	other.Return() // "a" is at its share: what is behind its ask goes ahead
	small := granted(t, behind)
	rest, _ := c.AskOf(context.Background(), "b", 20)
	held.Return() // "a" has its share, and 60 are free of the 100
	its := granted(t, of)
	after, last := waiting(t, c, "c", 20), waiting(t, c, "b", 5)
	small.Return() // 30 are free
	granted(t, after).Return()
	granted(t, last).Return()
	its.Return()
	rest.Return()
	if c.Held() != 0 {
		t.Fatalf("every grant given back leaves %d", c.Held())
	}

	// The head waits for the count's own room, so a small one behind it does too.
	all, _ := c.Ask(context.Background(), 90)
	head, tail := waiting(t, c, "a", 30), waiting(t, c, "b", 5)
	notYet(t, "an ask behind one that waits for the count's room", tail)
	all.Return()
	granted(t, head).Return()
	granted(t, tail).Return()
}

// A home's grant given back twice gives its share back once, and an ask whose
// context ends as it waits for its share takes nothing of it and leaves its turn
// to the next.
func TestAHomesShareIsGivenBackOnce(t *testing.T) {
	c := Shared(100, 40)
	first, _ := c.AskOf(context.Background(), "a", 30)
	second, _ := c.AskOf(context.Background(), "a", 10)
	first.Return()
	first.Return()
	if g, ok := c.AskOf(ended(), "a", 31); ok || g != nil || c.Held() != 10 {
		t.Fatalf("a grant given back twice gave its home's share back twice: holding %d", c.Held())
	}
	ctx, cancel := context.WithCancel(context.Background())
	left := make(chan bool, 1)
	go func() { _, ok := c.AskOf(ctx, "a", 35); left <- ok }()
	waitFor(t, func() bool { return waits(c) == 1 })
	next := waiting(t, c, "a", 30)
	cancel()
	if <-left {
		t.Fatal("an ask past its home's share was granted")
	}
	granted(t, next).Return()
	second.Return()
	if c.Held() != 0 || len(c.homes) != 0 {
		t.Fatalf("every grant given back leaves %d, of %v", c.Held(), c.homes)
	}
}

// ended is a context that is over.
func ended() context.Context {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	return ctx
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
