// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// idleFor shortens the idle bound for one test.
func idleFor(t *testing.T, d time.Duration) {
	saved := machineIdleFor
	machineIdleFor = d
	t.Cleanup(func() { machineIdleFor = saved })
}

// usedNow is what the pool holds now, as the report says it.
func (k *vmKeeper) usedNow() uint64 {
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	return k.s.ledger.Report("backends", 0, now()).Used
}

// A person's VM outlives their last session: a turn that starts after it
// joins the same VM, its boot identity unchanged. It ends once it has held
// no session for the idle bound, asked of its guest within the close's
// bound, and is released: the pool holds nothing of it after.
func TestAVMThatHeldNoSessionForTheIdleBoundEnds(t *testing.T) {
	idleFor(t, time.Hour)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	ms := int64(0)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
	k.expect(t, "released")
	m := k.machineOfAthanor("ath_a")
	k.s.endIdleMachines()
	f := k.guest.booted()[0]
	if f.ended() {
		t.Fatal("a VM within its idle bound ended")
	}
	again, _ := k.session(t, "s2", "ath_a", "vlt_a1", nil)
	if len(k.guest.booted()) != 1 || k.machineOfAthanor("ath_a") != m {
		t.Fatal("a turn after the last session ended did not join the same VM")
	}
	// Past its bound while a session lives, it stays.
	machineIdleFor = 0
	k.s.endIdleMachines()
	if f.ended() {
		t.Fatal("a VM holding a session ended at its idle bound")
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: again, GraceMs: &ms})
	k.expect(t, "released")
	k.s.endIdleMachines()
	vmEventually(t, "the idle VM's end", f.ended)
	select {
	case <-m.done:
	case <-time.After(20 * time.Second):
		t.Fatal("the idle VM was not released")
	}
	f.mu.Lock()
	asked, how := f.asked, f.how
	f.mu.Unlock()
	if asked != machineCloseWait || how != vm.EndAcknowledged {
		t.Fatalf("the idle VM's end was asked within %s and ended %s, want the close's bound and acknowledged", asked, how)
	}
	if used := k.usedNow(); used != 0 {
		t.Fatalf("the pool holds %d after the idle VM's release", used)
	}
}

// A VM that holds no session gives way to another person's start at a full
// pool, which is admitted once its room is free; one whose end is not
// acknowledged is killed, and released all the same.
func TestAnIdleVMGivesWayToAStartAtAFullPool(t *testing.T) {
	idleFor(t, time.Hour)
	for _, unacked := range []bool{false, true} {
		k := newVMKeeper(t)
		k.s.ledger = admission.New(2048<<20, false)
		k.disk(t, "ath_a", "vlt_a1")
		k.disk(t, "ath_b", "vlt_b1")
		id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
		f := k.guest.booted()[0]
		f.mu.Lock()
		f.used, f.unacked = 1800<<20, unacked
		f.mu.Unlock()
		ms := int64(0)
		k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
		k.expect(t, "released")
		// The VM's reading holds the pool past its allowances' time.
		k.s.read()()
		k.s.mu.Lock()
		k.s.ledger.Spawned(k.s.vms["ath_a"].entry, now().Add(-time.Minute))
		k.s.mu.Unlock()
		k.s.read()()
		k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-b", Kind: "program", Athanor: "ath_b", Subject: "mcp_b"})
		vmEventually(t, "the idle VM's end", f.ended)
		if m := k.next(t); m["type"] != "placed" || m["id"] != "p-b" {
			t.Fatalf("unacked %t: the start the idle VM gave way to answered %v", unacked, m)
		}
		if f.HowEnded() == vm.EndKilled != unacked {
			t.Fatalf("unacked %t: the VM ended %s", unacked, f.HowEnded())
		}
	}
}

// closeWithin shortens the close's bound for one test.
func closeWithin(t *testing.T, d time.Duration) {
	saved := machineCloseWait
	machineCloseWait = d
	t.Cleanup(func() { machineCloseWait = saved })
}

// At the keeper's end every person's VM is asked to end, all at once, each
// within the close's bound: one whose guest never answers is killed at the
// bound, one whose end began before and never ends is killed at the same
// bound, and the end of them all takes that bound once, not once for each.
// Each VM is said, the person named by nothing.
func TestTheKeepersEndAsksEveryVMToEndAtOnce(t *testing.T) {
	idleFor(t, time.Hour)
	const bound = 2 * time.Second
	closeWithin(t, bound)
	k := newVMKeeper(t)
	log := &lockedLog{}
	k.s.log = logx.NewWriter(log, "cyfr-locus", false)
	people := []string{"ath_a", "ath_b", "ath_c", "ath_d"}
	for i, athanor := range people {
		folder := "vlt_" + athanor[4:] + "1"
		k.disk(t, athanor, folder)
		id, _ := k.session(t, "s"+strconv.Itoa(i), athanor, folder, nil)
		ms := int64(0)
		k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
		k.expect(t, "released")
	}
	vms := k.guest.booted()
	if len(vms) != len(people) {
		t.Fatalf("%d VMs booted, want %d", len(vms), len(people))
	}
	a, b, c, d := vms[0], vms[1], vms[2], vms[3]
	// d's end began before the keeper's, and never ends by itself.
	d.mu.Lock()
	d.stuck = true
	d.mu.Unlock()
	k.s.endMachine(k.machineOfAthanor("ath_d"), "it held no session for a while")
	vmEventually(t, "d's end to begin", func() bool {
		d.mu.Lock()
		defer d.mu.Unlock()
		return d.asked != 0
	})
	// Each of the others waits, as its end begins, for all three to have
	// begun: one asked after another would wait for the one before it.
	var mu sync.Mutex
	begun := 0
	together := make(chan struct{})
	atOnce := true
	for _, f := range []*fakeVM{a, b, c} {
		f.mu.Lock()
		f.onEnd = func() {
			mu.Lock()
			begun++
			if begun == 3 {
				close(together)
			}
			mu.Unlock()
			select {
			case <-together:
			case <-time.After(bound):
				mu.Lock()
				atOnce = false
				mu.Unlock()
			}
		}
		f.mu.Unlock()
	}
	c.mu.Lock()
	c.silent = true
	c.mu.Unlock()
	began := time.Now()
	k.s.endMachines()
	took := time.Since(began)
	mu.Lock()
	if !atOnce || begun != 3 {
		t.Errorf("%d of three VMs were asked, not all at once (%t)", begun, atOnce)
	}
	mu.Unlock()
	for i, f := range vms {
		if !f.ended() {
			t.Errorf("%s's VM did not end at the keeper's end", people[i])
		}
	}
	for i, f := range []*fakeVM{a, b, c} {
		f.mu.Lock()
		asked := f.asked
		f.mu.Unlock()
		if asked != bound {
			t.Errorf("%s's VM was asked within %s, want the close's bound %s", people[i], asked, bound)
		}
	}
	if a.HowEnded() != vm.EndAcknowledged || b.HowEnded() != vm.EndAcknowledged {
		t.Errorf("the VMs that answered ended %s and %s, want acknowledged", a.HowEnded(), b.HowEnded())
	}
	if c.HowEnded() != vm.EndKilled || d.HowEnded() != vm.EndKilled {
		t.Errorf("the VM that never answered ended %s, the one whose end never ended %s: want both killed",
			c.HowEnded(), d.HowEnded())
	}
	if took < bound || took > bound+time.Second {
		t.Errorf("the VMs' end took %s, want the close's bound %s once", took, bound)
	}
	if n := len(log.lines("a person's VM ends: the keeper ends")); n != 3 {
		t.Errorf("%d VMs were said to end at the keeper's end, want 3", n)
	}
	// The one that never answered says so at its end, and the one whose
	// end began before says so at that end's too, besides the keeper's word.
	if n := len(log.lines("a person's VM whose end began before the keeper's had not ended within 2s: killed")); n != 1 {
		t.Errorf("the VM whose end began before is said killed by the keeper's end %d times, want once", n)
	}
	vmEventually(t, "both killed VMs said unacknowledged", func() bool {
		return len(log.lines("a person's VM's end was not acknowledged within 2s: killed")) == 2
	})
	for _, athanor := range people {
		if lines := log.lines(athanor); len(lines) != 0 {
			t.Errorf("the log names a person: %q", lines)
		}
	}
}

// A VM the guard's loss killed, its route made over the lost connection, is
// never asked to end at the keeper's end: its kill is its end, waited for
// within the close's bound like any end that began before the keeper's.
func TestAVMTheGuardsLossKilledIsNotAskedToEndAtTheKeepersEnd(t *testing.T) {
	const bound = time.Second
	closeWithin(t, bound)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	// The kill holds past the bound: a VM still running at the keeper's
	// end would be asked to end.
	gate := make(chan struct{})
	f.mu.Lock()
	f.killGate = gate
	f.mu.Unlock()
	k.s.guardLost(k.guard.conn)
	time.AfterFunc(2*bound, func() { close(gate) })
	k.s.endMachines()
	f.mu.Lock()
	asked := f.asked
	f.mu.Unlock()
	if asked != 0 {
		t.Fatalf("a VM the guard's loss killed was asked to end at the keeper's end, within %s", asked)
	}
	if !f.ended() || f.HowEnded() != vm.EndKilled {
		t.Fatalf("the VM the guard's loss killed ended %t, %q: want killed", f.ended(), f.HowEnded())
	}
}
