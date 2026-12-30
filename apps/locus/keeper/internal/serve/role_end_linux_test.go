// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/pool"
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

// Nor for a person's packs on their way into their VM: whether another start
// puts them, and this one waits to try again, or it puts them itself, part
// after part. The start is refused, and its place in the guest, its place here
// and its hold of the packs are each given back once, while the other roles go
// on.
func TestARolesEndWaitsForNoPacks(t *testing.T) {
	long := map[string]string{}
	for i := range 6 {
		long["p/"+strconv.Itoa(i)] = strings.Repeat(strconv.Itoa(i), protocol.MaxPackPartBytes)
	}
	for name, c := range map[string]struct {
		files map[string]string
		// answer is the guest's to a part.
		answer func(id string) any
	}{
		"another start puts them": {map[string]string{"p/a": "a"}, func(id string) any { return protocol.NewError(id, "", protocol.CodePacksBusy) }},
		"it puts them itself":     {long, func(id string) any { return protocol.NewPacksReply(id, protocol.PacksTaken) }},
	} {
		t.Run(name, func(t *testing.T) {
			bound := startsTimeout
			startsTimeout = 5 * time.Second
			t.Cleanup(func() { startsTimeout = bound })
			k := newVMKeeper(t)
			k.disk(t, "ath_a", "vlt_a1")
			digest := putPacks(t, k, "ath_a", c.files)
			first, more := make(chan struct{}), 0
			k.guest.mu.Lock()
			k.guest.answer = func(_ *fakeVM, q map[string]any) ([]any, bool) {
				if q["type"] != protocol.TypePacksPut {
					return nil, false
				}
				if more++; more == 1 {
					// The role ends once the guest has the first part, before it answers.
					k.s.mu.Lock()
					k.c.endBegins()
					k.s.mu.Unlock()
					close(first)
				}
				return []any{c.answer(q["id"].(string))}, true
			}
			k.guest.mu.Unlock()
			k.place(t, "p-s1", "ath_a")
			req := k.spawnReq("s1", "p-s1", "vlt_a1", nil)
			req.Packs = &protocol.SpawnPacks{Athanor: "ath_a", Digest: digest}
			go k.s.handleSpawn(k.c, req)
			<-first
			if !k.s.awaitStarts(k.c) {
				t.Fatal("the role's end waited past its bound for the start: the keeper would end")
			}
			vmEventually(t, "the guest to have its place back", func() bool { return slices.Contains(k.guest.requests(), protocol.TypeDrop) })
			var parts, drops, spawns int
			for _, r := range k.guest.requests() {
				switch r {
				case protocol.TypePacksPut:
					parts++
				case protocol.TypeDrop:
					drops++
				case protocol.TypeSpawn:
					spawns++
				}
			}
			if parts != 1 || drops != 1 || spawns != 0 {
				t.Errorf("after the role's end the guest was sent %d parts, its place back %d times and %d spawns, want the one part and the place once", parts, drops, spawns)
			}
			k.s.mu.Lock()
			places := len(k.c.places)
			k.s.mu.Unlock()
			if places != 0 {
				t.Errorf("the keeper still holds %d places of the role", places)
			}
			if err := k.s.packs.Remove("ath_a"); err != nil {
				t.Errorf("the start still holds the packs: %v", err)
			}
			builds := testClient(discard(t), pool.Spec{Name: "build", Reach: pool.ReachRouted}, Account{UID: os.Getuid(), GID: os.Getgid()})
			k.s.handle(builds, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "b", Kind: protocol.KindBuild, Athanor: "ath_b", Subject: "bld_b"})
			k.s.mu.Lock()
			p := builds.places["b"]
			k.s.mu.Unlock()
			if p == nil || !p.entry.Admitted() {
				t.Error("another role is given no place")
			}
		})
	}
}

// discard is a channel nobody reads.
func discard(t *testing.T) *os.File {
	t.Helper()
	f, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	return f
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
