// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package place

import (
	"context"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfrworks/cyfr/enterprise/internal/control"
	"github.com/cyfrworks/cyfr/enterprise/internal/homesock"
	"github.com/cyfrworks/cyfr/enterprise/internal/store"
)

// asked is what the node answers to what another says of a home by itself.
func (n *node) asked(to *node, kind, about string, q ask) reply {
	n.Helper()
	q.Once = "x"
	text, err := n.says(to.self, kind, about, q)
	must(n.T, err)
	is, err := n.sent(to, text)
	must(n.T, err)
	return is
}

// held is how much room the node holds, for all homes and for the one.
func (n *node) held(home string) (all, its int64, parts int) { return n.runs.reserved(home) }

// What a peer says is counted for every home, and is as much as there may be of it.
func TestWhatIsHeldIsNeverLessThanNothing(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	asks := a.opened(home)
	asks.is("a place", asks.place(question{}), placed, k[0])
	epoch, secret := a.credential(home, k[0]).Epoch, control.Secret(k[0].knows(home))
	for what, q := range map[string]ask{
		"less than nothing": {Memory: -8 * gib, Processors: 1}, "nothing": {Processors: 1}, "past what JSON spells": {Memory: homesock.Greatest + 1, Processors: 1},
		"no processors": {Memory: gib}, "fewer than none": {Memory: gib, Processors: -1}, "more than there may be": {Memory: gib, Processors: mostProcessors + 1},
	} {
		q.Secret, q.Epoch = secret, epoch+1
		if is := a.asked(k[0], asksProvision, home, q); is.Is != failed {
			t.Errorf("a credential for %s: %+v", what, is)
		}
		q.Secret, q.Epoch = "", epoch
		if is := a.asked(k[0], asksReserve, home, q); is.Is != failed {
			t.Errorf("room for %s: %+v", what, is)
		}
		if q.Memory != gib {
			if is := a.asked(k[0], asksRelease, home, q); is.Is != unknown {
				t.Errorf("%s is given back: %+v", what, is)
			}
		}
	}
	for _, wrong := range []int64{0, -1, homesock.Greatest, homesock.Greatest + 1} {
		if is := a.asked(k[0], asksProvision, home, ask{Epoch: wrong, Secret: secret, Memory: gib, Processors: 1}); is.Is != failed {
			t.Errorf("of epoch %d: %+v", wrong, is)
		}
	}
	if all, its, parts := k[0].held(home); all != gib || its != gib || parts != 1 || k[0].credential(home, k[0]).Epoch != epoch {
		t.Errorf("%d and %d bytes are held, in %d parts", all, its, parts)
	}
	a.sees()
	asks.is("then", asks.place(question{}), placed, k[0])
}

// Room is given back by the node by whose word the home is known, while it is.
func TestRoomIsGivenBackByWhoseHomeItIs(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	c := begins(t, "c", 0)
	trust(t, c, k[0])
	a.sees()
	asks := a.opened(home)
	asks.is("a place", asks.place(question{}), placed, k[0])
	holds := func(what string, want int64) {
		t.Helper()
		if _, its, _ := k[0].held(home); its != want {
			t.Errorf("%s: %d bytes are held, and not %d", what, its, want)
		}
	}
	if is := c.asked(k[0], asksRelease, home, ask{Memory: gib}); is.Is != unknown {
		t.Errorf("another node gives it back: %+v", is)
	}
	holds("another node said so", gib)
	if is := a.asked(k[0], asksRelease, home, ask{Memory: gib}); is.Is != done {
		t.Errorf("its own does not: %+v", is)
	}
	holds("its own said so", 0)
	// A home that is the node's own by now holds what it does for itself.
	k[0].has(home)
	k[0].runs.promises(home, gib)
	if is := a.asked(k[0], asksRelease, home, ask{Memory: gib}); is.Is != unknown {
		t.Errorf("the node that it left gives it back: %+v", is)
	}
	holds("the node that it left said so", gib)
}

// Whatever a home names, nothing is written down or kept by that, and nobody is asked who
// has nothing of it.
func TestAHomeThatGivesUpWhatItHasNotCostsNothing(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 2)
	a.sees()
	asks := a.opened(home)
	asks.is("a place", asks.place(question{node: k[0].self}), placed, k[0])
	before, said, seats := a.log.String(), len(a.saidOnce), len(a.seats)
	// Whoever connects where the other node is asked is counted.
	var asked atomic.Int64
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	must(t, err)
	defer listener.Close()
	must(t, a.rows.Dial(k[1].self, listener.Addr().String()))
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			asked.Add(1)
			_ = conn.Close()
		}
	}()
	for i := range 500 {
		for _, last := range []bool{false, true} {
			node := fmt.Sprintf("%032x", i)
			if i%5 == 0 {
				node = k[1].self
			}
			asks.is("one that it has not", asks.place(question{releases: true, node: node, last: last}), released, nil)
			asks.is("one that it has not", asks.place(question{leaves: node, memory: 1 << 45}), full, nil)
			asks.is("one that there is not", asks.place(question{node: fmt.Sprintf("%032x", i+1)}), unavailable, nil)
		}
	}
	if a.log.String() != before || len(a.saidOnce) != said || len(a.seats) != seats || asked.Load() != 0 || k[1].log.String() != "" {
		t.Errorf("%d things and %d seats are kept, another node was asked %d times, and it wrote down\n%s", len(a.saidOnce), len(a.seats), asked.Load(), a.log)
	}
	if !a.isAt(asks.opening, k[0].self) || k[0].knows(home) == "" {
		t.Error("it left where it is")
	}
}

// However often and for however much a home asks, there is room for the next.
func TestNoHomeHasAllTheRoomThereIs(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1) // Of 16 GiB.
	a.sees()
	asks, next := a.opened(home), a.opened(other)
	asks.is("more than half at once", asks.place(question{memory: 8*gib + 1}), full, nil)
	for range 2 {
		asks.is("a quarter", asks.place(question{memory: 4 * gib}), placed, k[0])
	}
	asks.is("a byte more than half", asks.place(question{memory: 1}), full, nil)
	next.is("another home", next.place(question{memory: 8 * gib}), placed, k[0])
	k[0].clock.goes(promisedFor)
	for range mostPromises {
		asks.is("a byte", asks.place(question{memory: 1}), placed, k[0])
	}
	measured := 0
	k[0].gauge.asked = func() { measured++ }
	asks.is("a byte too often", asks.place(question{memory: 1}), full, nil)
	if _, _, parts := k[0].held(home); parts != mostPromises || measured != 0 {
		t.Errorf("%d parts are held, and it was measured %d times", parts, measured)
	}
	next.is("another home", next.place(question{}), placed, k[0])
	k[0].clock.goes(promisedFor)
	asks.is("once that is over", asks.place(question{}), placed, k[0])
	// It is so on the home's own node as well.
	own := begins(t, "own", 16*gib)
	own.has(home)
	own.locus.Admit(store.Home{ID: home})
	asks = own.opened(home)
	asks.is("half of its own", asks.place(question{memory: 8 * gib}), placed, own)
	asks.is("more of it", asks.place(question{memory: 1}), full, nil)
}

// More of a home that is known at a node already has nothing be written there or here.
func TestMoreOfAHomeThatIsThereWritesNothing(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	asks := a.opened(home)
	first := asks.place(question{})
	at := filepath.Join(k[0].locus.Folder, "homes", home+".json")
	was, err := os.Stat(at)
	must(t, err)
	here, there := a.credential(home, k[0]), k[0].credential(home, k[0])
	for range 5 {
		if is := asks.place(question{node: k[0].self}); is.Credential != first.Credential {
			t.Errorf("it is told %+v", is)
		}
	}
	is, err := os.Stat(at)
	must(t, err)
	if !os.SameFile(was, is) || a.credential(home, k[0]) != here || k[0].credential(home, k[0]) != there {
		t.Error("something was written")
	}
	if _, its, _ := k[0].held(home); its != 6*gib {
		t.Errorf("%d bytes are held", its)
	}
	// Where it is known no more it is by another credential then.
	must(t, k[0].Pool.Untrust(t.Context(), a.self))
	must(t, k[0].rows.Trust(a.self, a.key.Public()))
	asks.is("after it was let go of there", asks.place(question{node: k[0].self}), placed, k[0])
	if k[0].knows(home) == first.Credential {
		t.Error("what was let go of is used again")
	}
}

// Each question has another node be asked: a home that asks without end waits.
func TestAHomeIsPaced(t *testing.T) {
	t.Parallel()
	a := begins(t, "a", 0)
	at, c := a.socket(home, user()), wire(t)
	began := time.Now()
	for range ahead + 2 {
		if said, err := asksAt(at, user(), unhex(t, c.Asks[0].Bytes)); err != nil || !strings.Contains(string(said), `"is":"unavailable"`) {
			t.Fatalf("it is answered %q, %v", said, err)
		}
	}
	if took := time.Since(began); took < each {
		t.Errorf("%d took %v", ahead+2, took)
	}
}

// What is asked is not done for one who has stopped waiting for it.
func TestNothingIsDoneForWhoeverIsGone(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	gives, err := k[0].runs.takes(t.Context())
	must(t, err)
	text, err := a.says(k[0].self, asksProvision, home, ask{Once: "x", Epoch: 1, Secret: control.Secret(strings.Repeat("0a", 32)), Memory: gib, Processors: 1})
	must(t, err)
	ctx, over := context.WithTimeout(t.Context(), 200*time.Millisecond)
	defer over()
	if _, err := a.sends(ctx, k[0].self, text); err == nil {
		t.Error("it is answered")
	}
	time.Sleep(200 * time.Millisecond) // That it is gone takes a moment to be known.
	gives()
	gives, err = k[0].runs.takes(t.Context())
	must(t, err)
	gives()
	if k[0].knows(home) != "" || k[0].credential(home, k[0]) != (store.Credential{}) {
		t.Error("a home is known for one who does not know it")
	}
	for range 50 { // It is as free as they are gone: each of the two may be seen first.
		if gives, err := k[0].runs.takes(ctx); err == nil {
			gives()
			t.Error("the turn is given to one who is gone")
		}
	}
}

// What stands in the way of one home's end stands in no other's.
func TestOneHomeThatIsNotLetGoOfHoldsUpNoOther(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	asks, next := a.opened(home), a.opened(other)
	asks.is("the first", asks.place(question{}), placed, k[0])
	next.is("the next", next.place(question{}), placed, k[0])
	// What is at its name is no file, and does not go.
	at := filepath.Join(k[0].locus.Folder, "homes", home+".json")
	must(t, os.Remove(at))
	must(t, os.MkdirAll(filepath.Join(at, "stuck"), 0o700))
	a.over(asks.opening)
	a.over(next.opening)
	for range 3 {
		a.settle(t.Context())
	}
	if k[0].knows(other) != "" || a.credential(other, k[0]).Live || !a.credential(home, k[0]).Live {
		t.Error("the next is known still, or the first is taken for gone")
	}
	if count := lines(a.log.String(), "told so again"); count != 1 {
		t.Errorf("it is written down %d times\n%s", count, a.log)
	}
	must(t, os.RemoveAll(at))
	a.settle(t.Context())
	if a.credential(home, k[0]).Live || len(a.seats) != 0 {
		t.Errorf("the first is tried still, and %d seats are kept", len(a.seats))
	}
}

func TestANodeThatIsTrustedAgainIsAsANewOne(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	asks := a.opened(home)
	first := asks.place(question{})
	must(t, a.Pool.Untrust(t.Context(), k[0].self))
	if len(a.seats) != 0 || a.isFresh(k[0].self) {
		t.Error("something of it is known still")
	}
	must(t, a.rows.Trust(k[0].self, k[0].key.Public()))
	must(t, a.rows.Dial(k[0].self, k[0].dials))
	asks.is("before it is heard", asks.place(question{}), unavailable, nil)
	a.sees()
	again := asks.place(question{})
	asks.is("once it is", again, placed, k[0])
	if again.Credential == first.Credential {
		t.Error("the home is known by what it was before")
	}
}

func TestANodeSpeaksWithItselfByNoConnection(t *testing.T) {
	t.Parallel()
	a := begins(t, "a", 16*gib)
	must(t, a.rows.Trust(a.self, a.key.Public()))
	must(t, a.rows.Dial(a.self, a.dials))
	text, err := a.says(a.self, asksReport, a.self, ask{Once: "x"})
	must(t, err)
	if _, err := a.sends(t.Context(), a.self, text); err == nil {
		t.Error("it is connected to itself")
	}
	a.sees()
	if a.isFresh(a.self) || a.log.String() != "" {
		t.Errorf("it asked itself: %s", a.log)
	}
}

func TestAnEpochThatThereIsNoneOfIsNotGoneOnFrom(t *testing.T) {
	t.Parallel()
	a, k := pair(t, 1)
	a.sees()
	for _, epoch := range []int64{homesock.Greatest, homesock.Greatest + 1} {
		must(t, k[0].rows.Heed(store.Credential{Home: home, Node: k[0].self, By: a.self, Epoch: epoch, Live: false}, a.key.Public(), false, nil))
		asks := a.opened(home)
		asks.is("one that heard the last there is", asks.place(question{}), unavailable, nil)
		if is := a.credential(home, k[0]); is.Epoch > 10 {
			t.Errorf("it goes on from %d", is.Epoch)
		}
	}
}

func TestABodyHasNothingAfterIt(t *testing.T) {
	for text, is := range map[string]bool{`{"once":"x"}`: true, `{"once":"x"} `: true, `{"once":"x"}}`: false, `{"once":"x"}]`: false, `{"once":"x"}{}`: false, `{"once":"x"}x`: false, `{"twice":"x"}`: false, "": false} {
		var q ask
		if err := body([]byte(text), &q); (err == nil) != is {
			t.Errorf("%s: %v", text, err)
		}
	}
}

// The keeper starts a virtual machine by this program, whose name its process has.
func TestAVirtualMachineIsCalledAsTheKeeperStartsIt(t *testing.T) {
	text, err := os.ReadFile("../../../apps/locus/keeper/internal/vm/wire.go")
	must(t, err)
	if !strings.Contains(string(text), `Firecracker = "/usr/lib/cyfr/guest/`+monitor+`"`) {
		t.Errorf("it is not called %s any more", monitor)
	}
}
