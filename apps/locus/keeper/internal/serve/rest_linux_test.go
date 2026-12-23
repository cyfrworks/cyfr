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
	k.releaseNow(t, id)
	if m := k.next(t); m["type"] != "placed" || m["id"] != "p-b" {
		t.Fatalf("the other person's start was answered %v", m)
	}
	if !f.ended() {
		t.Fatal("the start was placed beside the VM it needed the room of")
	}
}

// The guest's keeper admits what runs in its person's VM, so it is told what
// waits there, and its ask that a program give way reaches the program's
// role. One of a place it does not hold reaches no one.
func TestAGuestKnowsWhatWaitsAndAsksItToGiveWay(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1", "vlt_a2")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	heard := make(chan bool, 2)
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] != protocol.TypeRest {
			return nil, false
		}
		heard <- req["rests"].(bool)
		return []any{protocol.NewGiveWay("pl-none"), protocol.NewGiveWay(req["place"].(string))}, true
	}
	for _, rests := range []bool{true, false} {
		k.rests("p-s1", rests)
		if got := <-heard; got != rests {
			t.Fatalf("the guest was told its program waits: %t, want %t", got, rests)
		}
		if m := k.next(t); m["type"] != "give_way" || m["place"] != "p-s1" {
			t.Fatalf("its guest asked the program to give way, and its role was sent %v", m)
		}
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
