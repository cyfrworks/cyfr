// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// rests says of the session in place whether its program waits, as its role
// does.
func (k *vmKeeper) rests(place string, rests bool) {
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRest, Place: place, Rests: &rests})
}

// settled has every VM and session read past its starts' time, each VM at
// used.
func (k *vmKeeper) settled(t *testing.T, used uint64) {
	t.Helper()
	for _, f := range k.guest.booted() {
		f.mu.Lock()
		f.used = used
		f.mu.Unlock()
	}
	moveClock(t, admission.AllowanceFor+time.Second)
	k.s.read()()
}

// At a full machine another person's start takes the place of a program that
// waits: its role is asked to end it, then its VM, with nothing at work in it,
// ends too, and the start is placed. A program at work is not asked.
func TestAProgramThatWaitsGivesItsPlaceToAnotherPersonsStart(t *testing.T) {
	idleFor(t, time.Hour)
	k := newVMKeeper(t)
	k.s.ledger = admission.New(2048*mib, false)
	k.disk(t, "ath_a", "vlt_a1")
	k.disk(t, "ath_b", "vlt_b1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	k.settled(t, 1800*mib)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-b", Kind: "program", Athanor: "ath_b", Subject: "mcp_b"})
	f := k.guest.booted()[0]
	k.rests("p-s1", true)
	if m := k.next(t); m["type"] != "give_way" || m["place"] != "p-s1" {
		t.Fatalf("with a program that waits in a full machine the role was sent %v", m)
	}
	if f.ended() {
		t.Fatal("the VM ended with its program still in it")
	}
	// The room is given on before the release of who had it is said.
	ms := int64(0)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
	if m := k.expectEach(t, "released", "placed")["placed"]; m["id"] != "p-b" {
		t.Fatalf("the other person's start was answered %v", m)
	}
	if !f.ended() {
		t.Fatal("the start was placed beside the VM it needed the room of")
	}
}

// The guest's keeper admits what runs in its person's VM, so each reading of
// a session tells it whether the program waits, and its ask that a program
// give way reaches the program's role. One of a place it does not hold
// reaches no one.
func TestAGuestKnowsWhatWaitsAndAsksItToGiveWay(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1", "vlt_a2")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	heard := make(chan bool, 2)
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] != protocol.TypeMeasure {
			return nil, false
		}
		heard <- req["rests"].(bool)
		return []any{protocol.NewGiveWay("pl-none"), protocol.NewGiveWay(req["place"].(string))}, true
	}
	for _, rests := range []bool{true, false} {
		k.rests("p-s1", !rests)
		k.rests("p-s1", rests)
		k.s.read()()
		if got := <-heard; got != rests {
			t.Fatalf("the guest was told its program waits: %t, want %t", got, rests)
		}
		if m := k.next(t); m["type"] != "give_way" || m["place"] != "p-s1" {
			t.Fatalf("its guest asked the program to give way, and its role was sent %v", m)
		}
	}
}

// A VM's own keeper, whose requests a session's readings are, admits by what
// they say of its program: at rest it gives way, at work again it does not.
func TestAReadingSaysWhetherAProgramWaits(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	k.s.mu.Lock()
	place := k.c.places["p-s1"].entry
	k.s.mu.Unlock()
	for _, c := range []struct {
		says string
		want bool
	}{{`,"rests":true`, true}, {``, true}, {`,"rests":false`, false}, {``, false}} {
		k.s.handle(k.c, parsed(t, `{"v":21,"type":"measure","id":"m","place":"p-s1"`+c.says+`}`))
		k.next(t)
		k.s.mu.Lock()
		got := k.s.ledger.Rests(place)
		k.s.mu.Unlock()
		if got != c.want {
			t.Fatalf("after a reading asked with %q its program waits: %t, want %t", c.says, got, c.want)
		}
	}
}

// One person's VM stops reading its keeper's lines: whatever its sessions'
// role sends for them, another person's place is answered at once.
func TestAVMThatStopsReadingHoldsUpNoOtherPersonsStart(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.disk(t, "ath_b", "vlt_b1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	stop := make(chan struct{})
	t.Cleanup(func() { close(stop) })
	k.guest.answer = func(*fakeVM, map[string]any) ([]any, bool) {
		<-stop
		return nil, false
	}
	k.s.read()
	began := time.Now()
	k.rests("p-s1", true)
	k.rests("p-s1", false)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeSignal, SpawnID: id, Sig: "SIGTERM"})
	rows, cols := uint64(40), uint64(120)
	for range 2 {
		k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeResize, SpawnID: id, Rows: &rows, Cols: &cols})
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-b", Kind: "program", Athanor: "ath_b", Subject: "mcp_b"})
	if m := k.next(t); m["type"] != "placed" || m["id"] != "p-b" {
		t.Fatalf("the other person's start was answered %v", m)
	}
	if waited := time.Since(began); waited > 2*time.Second {
		t.Fatalf("the other person's start was answered after %s", waited)
	}
}

// A VM is idle from its last program's answer, not from the end of its wait:
// its program gone two minutes later, it ends at its idle bound from the
// answer, and never while the program is still in it.
func TestAVMIsIdleFromItsLastAnswer(t *testing.T) {
	idleFor(t, 10*time.Minute)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	m := k.machineOfAthanor("ath_a")
	k.rests("p-s1", true)
	moveClock(t, 2*time.Minute)
	k.releaseNow(t, id)
	moveClock(t, 7*time.Minute)
	k.s.endIdleMachines()
	if endBegun(k, m) {
		t.Fatal("the VM ended nine minutes after its last answer")
	}
	moveClock(t, time.Minute)
	k.s.endIdleMachines()
	if !endBegun(k, m) {
		t.Fatal("the VM is kept past ten minutes from its last answer")
	}
}
