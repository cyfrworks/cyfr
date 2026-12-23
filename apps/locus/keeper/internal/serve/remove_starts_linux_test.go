// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"bytes"
	"context"
	"encoding/json"
	"net/netip"
	"os"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// A scratch session's start found its person's disk before the removal's
// mark and began booting their VM, a boot that outlasts the removal's
// bound: the removal answers removing. Where the boot sets the VM it reads
// the mark again, kills that VM and refuses the start; the VM's release
// finishes the removal.
func TestABootBegunBeforeTheMarkEndsItsOwnVMAndTheRemovalFinishes(t *testing.T) {
	closeWithin(t, 300*time.Millisecond)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	givePacks(t, k.kept, "ath_a")
	inner := k.s.bootVM
	booting, boot := make(chan struct{}), make(chan struct{})
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		close(booting)
		<-boot
		return inner(b)
	}
	k.place(t, "p-s1", "ath_a")
	go k.s.handleSpawn(k.c, k.scratchReq("s1", "p-s1"))
	<-booting
	answer, before := k.removal(t, "d1", "ath_a")
	close(boot)
	if answer["state"] != protocol.DiskRemoving || len(before) != 0 {
		t.Fatalf("a removal whose person's VM boots past its bound answered %v after %v, want removing", answer, before)
	}
	if m := k.next(t); m["type"] != "error" || m["id"] != "s1" || m["code"] != protocol.CodeUnavailable {
		t.Fatalf("the start whose boot ended after the mark answered %v", m)
	}
	booted := k.guest.booted()
	if len(booted) != 1 {
		t.Fatalf("%d VMs booted, want the one begun before the mark", len(booted))
	}
	// The record goes before the index lets the disk go: the wait is for
	// all of it.
	vmEventually(t, "the removal's end at the VM's release", func() bool {
		return booted[0].ended() && k.leftOf("ath_a", "vlt_a1") == ""
	})
	if how := booted[0].HowEnded(); how != vm.EndKilled {
		t.Fatalf("the VM set after the mark ended %s, want killed", how)
	}
}

// A scratch session's start claimed its place before the removal's mark
// and is still resolving its hosts: the removal sees it by its named place
// and waits for it; the start, at its own gate after the mark, is refused
// and its place freed, and only then is the disk removed. No VM boots, and
// no disk is made again for the person.
func TestAStartClaimedBeforeTheMarkIsWaitedForAndRefused(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a")
	givePacks(t, k.kept, "ath_a")
	resolving, resolve := make(chan struct{}), make(chan struct{})
	var once sync.Once
	release := func() { once.Do(func() { close(resolve) }) }
	t.Cleanup(release)
	saved := lookupHost
	t.Cleanup(func() { lookupHost = saved })
	lookupHost = func(context.Context, string) ([]netip.Addr, error) {
		close(resolving)
		<-resolve
		return []netip.Addr{netip.MustParseAddr("203.0.113.7")}, nil
	}
	var steps []string
	k.s.removalStep = func(step string) {
		steps = append(steps, step)
		if step == "standing" {
			release()
		}
	}
	k.place(t, "p-s1", "ath_a")
	req := k.scratchReq("s1", "p-s1")
	req.Hosts = []string{"api.example.com"}
	go k.s.handleSpawn(k.c, req)
	<-resolving
	answer, before := k.removal(t, "d1", "ath_a")
	release()
	var refused map[string]any
	for _, m := range before {
		if m["id"] == "s1" {
			refused = m
		}
	}
	if refused == nil {
		refused = k.next(t)
	}
	if answer["state"] != protocol.DiskRemoved || !slices.Contains(steps, "standing") {
		t.Fatalf("the removal answered %v after %v, its steps %v: want it to wait for the start claimed before its mark", answer, before, steps)
	}
	if refused["type"] != "error" || refused["code"] != protocol.CodeUnavailable {
		t.Fatalf("the start claimed before the mark answered %v", refused)
	}
	k.removedWhole(t, "ath_a")
	if n := len(k.guest.booted()); n != 0 {
		t.Fatalf("%d VMs booted for a person whose disk was removed", n)
	}
	k.s.mu.Lock()
	named := k.s.named["ath_a"]
	k.s.mu.Unlock()
	if named != 0 {
		t.Fatalf("%d places of the removed person are still counted named", named)
	}
}

// A finish asked after its removal ended, the person since given a fresh
// disk, writes no mark: the fresh disk is not being removed and stands.
func TestALateFinishLeavesAFreshDiskAsItIs(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	if answer, _ := k.removal(t, "d1", "ath_a"); answer["state"] != protocol.DiskRemoved {
		t.Fatalf("the removal answered %v", answer)
	}
	k.disk(t, "ath_a", "vlt_new")
	fresh := recordOf(k.kept, "ath_a")
	if state, code := k.s.finishRemoval("a late release", "ath_a"); state != "" || code != "" {
		t.Fatalf("a late finish of a disk not being removed answered %q %q", state, code)
	}
	k.s.settleDisk("ath_a")
	k.s.mu.Lock()
	marked := k.s.removing("ath_a")
	k.s.mu.Unlock()
	if marked || !bytes.Equal(recordOf(k.kept, "ath_a"), fresh) || gone(k.kept.ImagePath("ath_a")) {
		t.Fatalf("a late finish changed the person's fresh disk: marked %t, record %s, image gone %t",
			marked, recordOf(k.kept, "ath_a"), gone(k.kept.ImagePath("ath_a")))
	}
}

// A person with no disk's record still has their packs removed: one whose
// packs came before any disk, and one whose never-kept disk was retired
// with their VM. The removal marks a record of no disk first, and nothing
// of it runs as any uid, uid 0 least of all; the record goes last.
func TestARemovalOfAPersonWithNoRecordRemovesTheirPacks(t *testing.T) {
	k := newVMKeeper(t)
	var retired []int
	k.s.retiring = func(acct Account, paths []string, grace time.Duration) int {
		retired = append(retired, acct.UID)
		return retiringPaths(acct, paths, grace)
	}
	var marked []home.Disk
	removing := "ath_p"
	k.s.removalStep = func(step string) {
		if step != "marked" {
			return
		}
		var d home.Disk
		if err := json.Unmarshal(recordOf(k.kept, removing), &d); err != nil {
			t.Errorf("the record at the mark does not read: %v", err)
		}
		marked = append(marked, d)
	}
	givePacks(t, k.kept, "ath_p")
	answer, _ := k.removal(t, "d1", "ath_p")
	if answer["state"] != protocol.DiskRemoved {
		t.Fatalf("the removal of a person with packs and no disk answered %v", answer)
	}
	k.removedWhole(t, "ath_p")
	if len(marked) != 1 || marked[0].Form != home.FormNone || !marked[0].Removing || marked[0].UID != 0 || len(marked[0].Homes) != 0 {
		t.Fatalf("the removal's mark was %+v, want a record of no disk, marked", marked)
	}
	if len(retired) != 0 {
		t.Fatalf("a record of no disk retired uids %v", retired)
	}

	// A never-kept disk, retired with its VM as settleDisk does.
	d := home.Disk{Athanor: "ath_q", Form: home.FormImage, UID: os.Getuid(), Homes: []string{}, Unkept: true}
	if err := k.s.putDisk(d); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(k.kept.ImagePath("ath_q"), nil, home.ImageMode); err != nil {
		t.Fatal(err)
	}
	givePacks(t, k.kept, "ath_q")
	k.s.settleDisk("ath_q")
	if recordOf(k.kept, "ath_q") != nil {
		t.Fatal("the never-kept disk was not retired as at its VM's release")
	}
	removing = "ath_q"
	if answer, _ := k.removal(t, "d2", "ath_q"); answer["state"] != protocol.DiskRemoved {
		t.Fatalf("the removal answered %v", answer)
	}
	k.removedWhole(t, "ath_q")
	if len(retired) != 0 || len(marked) != 2 || marked[1].Form != home.FormNone {
		t.Fatalf("a record of no disk retired uids %v, the marks were %+v", retired, marked)
	}
}

// Two disks a keeper killed part way left marked are both finished at its
// next start, each whole.
func TestEveryMarkedDiskIsFinishedAtTheStart(t *testing.T) {
	k := newVMKeeper(t)
	for _, a := range []string{"ath_a", "ath_b"} {
		k.disk(t, a, "vlt_"+a)
		givePacks(t, k.kept, a)
		k.s.mu.Lock()
		d := *k.s.disks[a]
		k.s.mu.Unlock()
		d.Removing = true
		if err := k.s.putDisk(d); err != nil {
			t.Fatal(err)
		}
	}
	k.s.finishRemovals()
	k.removedWhole(t, "ath_a", "vlt_ath_a")
	k.removedWhole(t, "ath_b", "vlt_ath_b")
}

// A marked disk whose removal is asked for while the keeper's start still
// finishes another's is removed at the ask, and the log says nothing of it
// left.
func TestAMarkedDiskRemovedByAnAskBeforeItsTurnIsNotLoggedAsLeft(t *testing.T) {
	k := newVMKeeper(t)
	log := &lockedLog{}
	k.s.log = logx.NewWriter(log, "cyfr-locus", false)
	for _, a := range []string{"ath_a", "ath_b"} {
		k.disk(t, a, "vlt_"+a)
		k.s.mu.Lock()
		d := *k.s.disks[a]
		k.s.mu.Unlock()
		d.Removing = true
		if err := k.s.putDisk(d); err != nil {
			t.Fatal(err)
		}
	}
	var asked atomic.Bool
	k.s.removalStep = func(string) {
		if !asked.CompareAndSwap(false, true) {
			return // the asked removal's own steps
		}
		if answer, _ := k.removal(t, "d1", "ath_b"); answer["state"] != protocol.DiskRemoved {
			t.Errorf("the ask during the first's removal answered %v", answer)
		}
	}
	k.s.finishRemovals()
	k.removedWhole(t, "ath_a", "vlt_ath_a")
	k.removedWhole(t, "ath_b", "vlt_ath_b")
	if said := log.lines("is not removed"); len(said) != 0 {
		t.Fatalf("both disks are removed and the log says %q", said)
	}
}

// A session whose VM follows one still ending waits for that release; a
// removal marked meanwhile waits for both, and at the release the follower
// reads the mark again and boots nothing: it is refused, and the disk goes.
func TestAFollowersBootAfterTheLastReleaseReadsTheMarkAndBootsNothing(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1", "vlt_a2")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	m := k.machineOfAthanor("ath_a")
	k.guard.mu.Lock()
	k.guard.refuseClears = 1
	k.guard.mu.Unlock()
	k.guest.booted()[0].end(vm.EndOwnExit, cgroup.NotKilled)
	k.expect(t, "exited")
	k.expect(t, "released")
	vmEventually(t, "the refused clear's record", func() bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		_, held := k.s.uncleared[m.id]
		return held
	})
	k.place(t, "p-s2", "ath_a")
	next := k.machineOfAthanor("ath_a")
	if next == m || next.prev != m {
		t.Fatal("the person's next place names the VM still ending, or one that does not follow it")
	}
	// A scratch start, which holds no home's lock as it waits.
	go k.s.handleSpawn(k.c, k.scratchReq("s2", "p-s2"))
	vmEventually(t, "the follower's boot waiting", func() bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		return next.booting
	})
	k.s.removalStep = func(step string) {
		if step == "standing" {
			sweepRoutes(k.s)
		}
	}
	answer, before := k.removal(t, "d1", "ath_a")
	var refused map[string]any
	for _, line := range before {
		if line["id"] == "s2" {
			refused = line
		}
	}
	if refused == nil {
		refused = k.next(t)
	}
	if answer["state"] != protocol.DiskRemoved {
		t.Fatalf("the removal answered %v after %v", answer, before)
	}
	if refused["type"] != "error" || refused["id"] != "s2" || refused["code"] != protocol.CodeUnavailable {
		t.Fatalf("the follower's start answered %v", refused)
	}
	if n := len(k.guest.booted()); n != 1 {
		t.Fatalf("%d VMs booted, want the first alone: the follower booted after the mark", n)
	}
	k.removedWhole(t, "ath_a", "vlt_a1", "vlt_a2")
}

// A disk's retirement runs as its uid only under the uid's lock, which a
// start of the uid and its full retirement take too.
func TestADisksRetirementHoldsItsUIDsLock(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	asked := 0
	k.s.retiring = func(acct Account, paths []string, grace time.Duration) int {
		asked++
		if lock := k.s.keptLock(acct.UID); lock.TryLock() {
			lock.Unlock()
			t.Errorf("uid %d's disk was retired without its lock", acct.UID)
		}
		return retiringPaths(acct, paths, grace)
	}
	if answer, _ := k.removal(t, "d1", "ath_a"); answer["state"] != protocol.DiskRemoved {
		t.Fatalf("the removal answered %v", answer)
	}
	if asked != 1 {
		t.Fatalf("the disk was retired %d times, want once", asked)
	}
	k.removedWhole(t, "ath_a", "vlt_a1")
}
