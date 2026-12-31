// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// moved is how far a test has moved the keeper's clock ahead (moveClock).
var moved atomic.Int64

func init() {
	now = func() time.Time { return time.Now().Add(time.Duration(moved.Load())) }
}

// moveClock moves the keeper's clock ahead by d, until t ends.
func moveClock(t *testing.T, d time.Duration) {
	moved.Add(int64(d))
	t.Cleanup(func() { moved.Store(0) })
}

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
	return k.s.ledger.Report("backends", 0, nil, now()).Used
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

// releaseNow releases spawn id at once, answered released.
func releaseNow(t *testing.T, k *vmKeeper, id string) {
	t.Helper()
	ms := int64(0)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
	k.expect(t, "released")
}

// endingFollowerGone begins the end of athanor's idle VM, one whose guest's
// end never ends by itself, then places a session of the person's, which
// names their next VM, waiting for that one's release, and drops the place
// before that VM boots, as a role's end frees its places (endClient): the
// next VM goes unbooted. It answers the ending VM and its machine.
func endingFollowerGone(t *testing.T, k *vmKeeper, athanor string) (*fakeVM, *machine) {
	t.Helper()
	m := k.machineOfAthanor(athanor)
	f := m.vm.(*fakeVM)
	f.mu.Lock()
	f.stuck = true
	f.mu.Unlock()
	k.s.endMachine(m, "it held no session for a while")
	vmEventually(t, "the VM's end to begin", func() bool {
		f.mu.Lock()
		defer f.mu.Unlock()
		return f.asked != 0
	})
	k.place(t, "p-next", athanor)
	next := k.machineOfAthanor(athanor)
	if next == m || next.prev != m {
		t.Fatalf("the person's place names %p, following %p, want a VM that follows the ending one %p", next, next.prev, m)
	}
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: "p-next"})
	vmEventually(t, "the next VM to go unbooted", func() bool { return released(next) })
	if f.ended() {
		t.Fatal("the ending VM ended before the test's ask")
	}
	return f, m
}

// A person's VM whose end began, followed by their next VM, which went
// unbooted when its place was dropped, is still the person's: the keeper's
// end waits for it within the close's bound and kills it there.
func TestAnEndingVMWhoseFollowerWentIsWaitedForAtTheKeepersEnd(t *testing.T) {
	idleFor(t, time.Hour)
	const bound = time.Second
	closeWithin(t, bound)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	releaseNow(t, k, id)
	f, _ := endingFollowerGone(t, k, "ath_a")
	began := time.Now()
	k.s.endMachines()
	took := time.Since(began)
	if !f.ended() || f.HowEnded() != vm.EndKilled {
		t.Fatalf("the ending VM whose follower went ended %t, %q at the keeper's end (in %s): want it waited for and killed",
			f.ended(), f.HowEnded(), took)
	}
	if took < bound || took > bound+time.Second {
		t.Fatalf("the keeper's end took %s, want the close's bound %s", took, bound)
	}
}

// A person's next VM, once the one that followed their ending VM went
// unbooted, still waits for the ending VM's release before it boots: two
// VMs never run on one disk.
func TestAPersonsNextVMWaitsForTheEndingOneWhoseFollowerWent(t *testing.T) {
	idleFor(t, time.Hour)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	releaseNow(t, k, id)
	f, m := endingFollowerGone(t, k, "ath_a")
	var mu sync.Mutex
	var endedAtBoot []bool
	boot := k.s.bootVM
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		mu.Lock()
		endedAtBoot = append(endedAtBoot, f.ended())
		mu.Unlock()
		return boot(b)
	}
	k.place(t, "p-s2", "ath_a")
	go k.s.handleSpawn(k.c, k.spawnReq("s2", "p-s2", "vlt_a1", nil))
	var next *machine
	vmEventually(t, "the person's next VM to begin its boot", func() bool {
		k.s.mu.Lock()
		defer k.s.mu.Unlock()
		next = k.s.vms["ath_a"]
		return next != m && next != nil && (next.booting || next.vm != nil)
	})
	k.s.mu.Lock()
	prev := next.prev
	k.s.mu.Unlock()
	if prev != m {
		t.Fatalf("the person's next VM follows %p, want the ending VM %p: it boots beside it", prev, m)
	}
	f.Kill()
	if got := k.expect(t, "spawned"); got["id"] != "s2" {
		t.Fatalf("the person's next session answered %v", got)
	}
	mu.Lock()
	defer mu.Unlock()
	if len(endedAtBoot) != 1 || !endedAtBoot[0] {
		t.Fatalf("the person's next VM booted with the ending one ended %v, want once, after its end", endedAtBoot)
	}
}

// A never-kept disk is not retired while its person's VM still runs, though
// the VM that followed it went unbooted, whose going retires such a disk;
// it is retired at the VM's release.
func TestANeverKeptDiskStaysWhileItsEndingVMRuns(t *testing.T) {
	if _, err := os.Stat(home.Mke2fs); err != nil {
		t.Skipf("this host has no %s for the person's image: %v", home.Mke2fs, err)
	}
	anyUID(t)
	idleFor(t, time.Hour)
	k := newVMKeeper(t)
	k.place(t, "p-s1", "ath_a")
	k.s.handleSpawn(k.c, k.scratchReq("s1", "p-s1"))
	m := k.next(t)
	if m["type"] != "spawned" {
		t.Fatalf("the scratch session answered %v", m)
	}
	releaseNow(t, k, m["spawn_id"].(string))
	if d := diskOf(k, "ath_a"); d == nil || !d.Unkept {
		t.Fatalf("the scratch-only person's disk is %+v, want one never kept", d)
	}
	f, vmOf := endingFollowerGone(t, k, "ath_a")
	// Its going asked the disk's retirement; this one, under the same lock,
	// comes after it.
	k.s.settleDisk("ath_a")
	if d := diskOf(k, "ath_a"); d == nil {
		t.Fatal("the never-kept disk was retired while its person's VM still runs")
	}
	if _, err := os.Stat(k.kept.ImagePath("ath_a")); err != nil {
		t.Fatalf("the never-kept disk's image while its VM runs: %v", err)
	}
	f.Kill()
	vmEventually(t, "the VM's release", func() bool { return released(vmOf) })
	vmEventually(t, "the never-kept disk's retirement at its VM's release", func() bool { return diskOf(k, "ath_a") == nil })
}

// A person's next VM that goes unbooted after the ending VM it followed was
// released leaves the person no entry: only a VM still ending becomes their
// entry again (forgetUnbooted), never one already released.
func TestAFollowerGoneAfterItsEndingVMsReleaseLeavesNoEntry(t *testing.T) {
	idleFor(t, time.Hour)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	releaseNow(t, k, id)
	m := k.machineOfAthanor("ath_a")
	f := m.vm.(*fakeVM)
	t.Cleanup(f.Kill)
	f.mu.Lock()
	f.stuck = true
	f.mu.Unlock()
	k.s.endMachine(m, "it held no session for a while")
	vmEventually(t, "the VM's end to begin", func() bool {
		f.mu.Lock()
		defer f.mu.Unlock()
		return f.asked != 0
	})
	k.place(t, "p-next", "ath_a")
	next := k.machineOfAthanor("ath_a")
	if next == m || next.prev != m {
		t.Fatalf("the person's place names %p, following %p, want a VM that follows the ending one %p", next, next.prev, m)
	}
	f.Kill()
	vmEventually(t, "the ending VM's release", func() bool { return released(m) })
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeDrop, Place: "p-next"})
	vmEventually(t, "the next VM to go unbooted", func() bool { return released(next) })
	if e := k.machineOfAthanor("ath_a"); e != nil {
		t.Fatalf("the person's entry is %p once their next VM went after the VM it followed (%p) was released: want none", e, m)
	}
}

// An idle VM's end, which the keeper asked for and its guest acknowledged,
// is said as its ordinary end, naming why it was asked; a VMM that ends by
// itself with a session in it is still a warning, said as it was.
func TestAnAskedIdleEndIsSaidWithItsReasonAndAnUnaskedOneIsAWarning(t *testing.T) {
	idleFor(t, 0)
	k := newVMKeeper(t)
	log := &lockedLog{}
	k.s.log = logx.NewWriter(log, "cyfr-locus", false)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	ms := int64(0)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
	k.expect(t, "released")
	m := k.machineOfAthanor("ath_a")
	k.s.endIdleMachines()
	select {
	case <-m.done:
	case <-time.After(20 * time.Second):
		t.Fatal("the idle VM was not released")
	}
	want := []string{"[cyfr-locus] info: a person's VM ended: it held no session for 0s (acknowledged; its VMM ended with 0)"}
	if got := log.lines("VM ended"); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("the idle VM's end was said %q, want %q", got, want)
	}

	k.session(t, "s2", "ath_a", "vlt_a1", nil)
	// Its control connection stands at its end, so the VM's end, not the
	// relay's, ends the session it holds.
	second := k.guest.booted()[1]
	second.mu.Lock()
	second.keepControls = true
	second.mu.Unlock()
	second.end(vm.EndOwnExit, cgroup.NotKilled)
	k.expect(t, "exited")
	k.expect(t, "released")
	want = append(want, "[cyfr-locus] warning: a person's VM ended (own exit; its VMM ended with 0): its 1 sessions end with it")
	if got := log.lines("VM ended"); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("the VMs' ends were said %q, want %q", got, want)
	}
}

// An idle VM asked to end, whose guest acknowledged, and whose VMM the
// kernel then killed for memory before it exited by itself (its machine
// says acknowledged), is the kernel ending a VM for memory: a warning.
func TestAnAcknowledgedEndTheKernelKilledForMemoryIsAWarning(t *testing.T) {
	idleFor(t, 0)
	k := newVMKeeper(t)
	log := &lockedLog{}
	k.s.log = logx.NewWriter(log, "cyfr-locus", false)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	ms := int64(0)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
	k.expect(t, "released")
	f := k.guest.booted()[0]
	f.mu.Lock()
	f.stuck = true
	f.mu.Unlock()
	m := k.machineOfAthanor("ath_a")
	k.s.endIdleMachines()
	f.end(vm.EndAcknowledged, cgroup.Above)
	select {
	case <-m.done:
	case <-time.After(20 * time.Second):
		t.Fatal("the VM was not released")
	}
	want := []string{"[cyfr-locus] warning: a person's VM ended (acknowledged; its VMM ended with 0): its 0 sessions end with it"}
	if got := log.lines("VM ended"); strings.Join(got, "\n") != strings.Join(want, "\n") {
		t.Fatalf("an acknowledged end the kernel killed for memory was said %q, want %q", got, want)
	}
}
