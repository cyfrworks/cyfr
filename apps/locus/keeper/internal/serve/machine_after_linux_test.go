// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"testing"

	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// What a person starts right after their VM ended, or was told to end, is
// started in their next VM: it is not refused, and that VM never runs beside
// the last one.

// startsInTheNext places a session of ath_a's, whose VM m ends, and has it start:
// it is in the next VM, which boots once letGo lets m's end come and m is released.
func startsInTheNext(t *testing.T, k *vmKeeper, m *machine, letGo func()) {
	t.Helper()
	k.place(t, "p-s2", "ath_a")
	next := k.machineOfAthanor("ath_a")
	if next == m || next.prev != m {
		t.Fatalf("the person's next place names %p, following %p, want a VM that follows the one that ends, %p", next, next.prev, m)
	}
	boot := k.s.bootVM
	early := make(chan bool, 1)
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		early <- !released(m)
		return boot(b)
	}
	go k.s.handleSpawn(k.c, k.spawnReq("s2", "p-s2", "vlt_a1", nil))
	vmEventually(t, "the next VM's boot waiting", func() bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		return next.booting
	})
	letGo()
	if got := k.expect(t, "spawned"); got["id"] != "s2" {
		t.Fatalf("the person's next start answered %v", got)
	}
	if <-early {
		t.Fatal("the person's next VM booted before the last one was released")
	}
}

// Once a session is told that it ended with its VM, that VM takes no start,
// however late what else follows of the VM's end comes: here it waits, as it
// does while a VM is written to be put to sleep.
func TestAStartAfterAVMEndedIsTheNextVMs(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	m := k.machineOfAthanor("ath_a")
	handed := make(chan struct{})
	k.s.mu.Lock()
	m.handing = handed
	k.s.mu.Unlock()
	goOn := func() {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		if m.handing != nil {
			m.handing = nil
			close(handed)
		}
	}
	t.Cleanup(goOn)
	k.guest.booted()[0].end(vm.EndOwnExit, cgroup.NotKilled)
	k.expect(t, "exited")
	k.expect(t, "released")
	startsInTheNext(t, k, m, goOn)
}

// killHeld has ath_a's VM told to end while its VMM's kill is still to come,
// and answers what lets that kill through.
func killHeld(t *testing.T, k *vmKeeper, m *machine) func() {
	t.Helper()
	gate := make(chan struct{})
	f := k.guest.booted()[0]
	f.mu.Lock()
	f.killGate = gate
	f.mu.Unlock()
	open := false
	letGo := func() {
		if !open {
			open = true
			close(gate)
		}
	}
	t.Cleanup(letGo)
	k.s.loseMachine(m, "a test")
	return letGo
}

// A VM that was told to end takes no start, though its VMM still runs.
func TestAStartAfterAVMWasToldToEndIsTheNextVMs(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	m := k.machineOfAthanor("ath_a")
	startsInTheNext(t, k, m, killHeld(t, k, m))
}

// The guard's loss ends a VM that was told to end and still runs, though the
// person's next one follows it: nothing routed over that connection outlives it.
func TestTheGuardsLossEndsAVMThatTheNextOneFollows(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	m := k.machineOfAthanor("ath_a")
	killHeld(t, k, m)
	k.place(t, "p-s2", "ath_a")
	if next := k.machineOfAthanor("ath_a"); next.prev != m {
		t.Fatalf("the person's next place names a VM that follows %p, want %p", next.prev, m)
	}
	k.s.guardLost(k.guard.conn)
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	if !m.cut {
		t.Fatal("the guard's loss passed over a VM routed over it")
	}
}
