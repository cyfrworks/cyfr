// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// A place the keeper read before its role's end, and handles after it, is
// charged to nobody: no work of the role's will ever name it, and its person's
// VM is theirs to rest.
func TestAPlaceHandledAfterItsRolesEndIsNotCharged(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.s.mu.Lock()
	k.c.endBegins()
	k.s.mu.Unlock()
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-late", Kind: "program", Athanor: "ath_a", Subject: "mcp_late"})
	k.s.mu.Lock()
	places, used := len(k.c.places), k.s.ledger.Report("backends", 0, nil, now()).Used
	k.s.mu.Unlock()
	if m := k.machineOfAthanor("ath_a"); places != 0 || used != 0 || m != nil {
		t.Fatalf("after its role's end the keeper holds %d places and %d bytes for them, and a VM for their person: %t", places, used, m != nil)
	}
}

// A role that ends is started again, and the keeper goes on for every other
// home, though a session's start of the role's waits for its person's VM for
// longer than the role's end waits for its starts. What the start waited for
// goes on, and nothing of the session is left in it.
func TestARolesEndWaitsForNoVM(t *testing.T) {
	for name, held := range map[string]func(t *testing.T, k *vmKeeper) (waits func() bool, goesOn func()){
		"the last one's release": func(t *testing.T, k *vmKeeper) (func() bool, func()) {
			k.session(t, "s0", "ath_a", "vlt_a1", nil)
			k.guard.mu.Lock()
			k.guard.refuseClears = 1
			k.guard.mu.Unlock()
			last := k.machineOfAthanor("ath_a")
			k.guest.booted()[0].end(vm.EndOwnExit, cgroup.NotKilled)
			k.expect(t, "exited")
			k.expect(t, "released")
			vmEventually(t, "the refused clear's record", func() bool {
				k.s.mu.Lock()
				defer k.s.mu.Unlock()
				_, held := k.s.uncleared[last.id]
				return held
			})
			return func() bool {
				k.s.mu.Lock()
				defer k.s.mu.Unlock()
				next := k.s.vms["ath_a"]
				return next != nil && next != last && next.booting
			}, func() { sweepRoutes(k.s) }
		},
		"its boot": func(t *testing.T, k *vmKeeper) (func() bool, func()) {
			boots, gate := make(chan struct{}), make(chan struct{})
			k.s.bootVM = func(b vmBoot) (guestVM, error) {
				close(boots)
				<-gate
				return k.guest.boot(b)
			}
			return func() bool {
				select {
				case <-boots:
					return true
				default:
					return false
				}
			}, func() { close(gate) }
		},
	} {
		t.Run(name, func(t *testing.T) {
			idleFor(t, 0)
			bound := startsTimeout
			startsTimeout = 5 * time.Second
			t.Cleanup(func() { startsTimeout = bound })
			k := newVMKeeper(t)
			k.disk(t, "ath_a", "vlt_a1", "vlt_a2")
			waits, goesOn := held(t, k)
			k.place(t, "p-s1", "ath_a")
			go k.s.handleSpawn(k.c, k.spawnReq("s1", "p-s1", "vlt_a2", nil))
			vmEventually(t, "the start waiting for its person's VM", waits)
			k.s.mu.Lock()
			k.c.endBegins()
			k.s.mu.Unlock()
			if !k.s.awaitStarts(k.c) {
				t.Error("the role's end waited past its bound for the start: the keeper would end")
			}
			goesOn()
			vmEventually(t, "the person's VM to rest with nothing in it", func() bool {
				k.s.endIdleMachines()
				k.s.finishMachines()
				k.s.mu.Lock()
				defer k.s.mu.Unlock()
				return k.s.vms["ath_a"] == nil && len(k.c.places) == 0 && k.s.ledger.Report("backends", 0, nil, now()).Used == 0
			})
		})
	}
}

// The same of a VM that sleeps: a role's end leaves its waking.
func TestARolesEndWaitsForNoVMsWaking(t *testing.T) {
	k := newSleepKeeper(t, encrypted)
	k.waits(t, "ath_a")
	k.sleeps(t, "ath_a")
	m := k.machineOfAthanor("ath_a")
	wakes, gate := make(chan struct{}), make(chan struct{})
	k.s.onStep = func(step string) {
		if step == "wakes" {
			close(wakes)
			<-gate
		}
	}
	waited := make(chan bool, 1)
	go func() { waited <- k.s.awaitWhole(m, k.c.gone) }()
	<-wakes
	k.s.mu.Lock()
	k.c.endBegins()
	k.s.mu.Unlock()
	select {
	case whole := <-waited:
		if whole {
			t.Error("the VM is said to run while it still wakes")
		}
	case <-time.After(5 * time.Second):
		t.Error("the role's end is waited out by its start, until the VM has woken")
	}
	close(gate)
	vmEventually(t, "the VM to have woken", func() bool { return !k.asleep("ath_a") })
}
