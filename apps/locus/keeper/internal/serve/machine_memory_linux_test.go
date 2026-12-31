// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"context"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/logx"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
)

const mib = 1 << 20

// shown is the memory f's programs see, in MiB: its boot's and what it has
// plugged.
func (f *fakeVM) shown() int {
	plugged, _ := f.Plugged(context.Background())
	return f.boot.BootMiB + plugged
}

// releaseNow releases a spawn at once and reads its release.
func (k *vmKeeper) releaseNow(t *testing.T, id string) {
	t.Helper()
	ms := int64(0)
	k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypeRelease, SpawnID: id, GraceMs: &ms})
	k.expect(t, "released")
}

// A person's VM is told what its start was admitted with, then may hold
// what its guest asks, up to its ceiling and no further, the pool charged
// so; and what it gives back the pool has again once a start's time is up.
func TestAPersonsVMMayHoldWhatItAsksUpToItsCeiling(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	first := int((admission.Allowance(admission.Session) + admission.MachineBytes - vm.GroupSlackBytes) / mib)
	if got := f.may(t); got != first {
		t.Fatalf("a VM just started may hold %d MiB, want %d", got, first)
	}
	for _, c := range []struct{ ask, may int }{{2048, 2048}, {1 << 20, 8128}, {1024, 1024}} {
		f.ask(t, c.ask)
		if got := f.may(t); got != c.may {
			t.Fatalf("asked for %d MiB the VM may hold %d, want %d", c.ask, got, c.may)
		}
		if got, want := k.usedNow(), uint64(c.may)*mib+vm.GroupSlackBytes; got != want {
			t.Fatalf("the pool holds %d for a VM that may hold %d MiB, want %d", got, c.may, want)
		}
	}
}

// The ceiling is the operator's, lower or higher than the one of none set,
// whatever the VM is made for: a session's start, or a reset or a
// retirement of a folder that comes before any, whose VM the session joins.
func TestAPersonsVMsCeilingIsTheOperatorsWhateverMakesIt(t *testing.T) {
	idleFor(t, time.Hour)
	for _, first := range []string{"", protocol.TypeHomeReset, protocol.TypeHomeRetire} {
		for _, ceiling := range []uint64{3072, 12288} {
			k := newVMKeeper(t)
			k.disk(t, "ath_a", "vlt_a1", "vlt_a2")
			most := ceiling * mib
			if first != "" {
				k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: first, ID: "r1", Home: "vlt_a2", Athanor: "ath_a", AthanorMax: &most})
				if m := k.next(t); m["type"] == "error" {
					t.Fatalf("%s: %v", first, m)
				}
			}
			k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: "p-s1", Kind: "program", Athanor: "ath_a", Subject: "mcp_s1", AthanorMax: &most})
			k.expect(t, "placed")
			k.s.handleSpawn(k.c, k.spawnReq("s1", "p-s1", "vlt_a1", nil))
			k.expect(t, "spawned")
			if n := len(k.guest.booted()); n != 1 {
				t.Fatalf("%s, then a session: %d VMs", first, n)
			}
			f := k.guest.booted()[0]
			f.may(t)
			f.ask(t, 1<<20)
			if got := f.may(t); got != f.boot.MemoryMiB {
				t.Fatalf("%s: made for %d MiB the VM may hold %d", first, f.boot.MemoryMiB, got)
			}
			if got := k.usedNow(); got != most {
				t.Fatalf("%s: with a ceiling of %d MiB the pool holds %d for all the VM may be", first, ceiling, got/mib)
			}
		}
	}
}

// A session's programs see 4 GiB from their start, though the VM booted
// with less and may hold less; more as it may hold more; and a VM at rest
// gives back what it showed them.
func TestAVMShowsASessionMoreThanItHoldsAndGivesItBackAtRest(t *testing.T) {
	idleFor(t, 2*time.Hour)
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	if f.boot.BootMiB != 1600 || f.shown() < 4096 {
		t.Fatalf("a session started in a VM of %d MiB, booted with %d", f.shown(), f.boot.BootMiB)
	}
	f.may(t)
	f.ask(t, 6144)
	f.may(t)
	vmEventually(t, "memory plugged beyond what the VM may hold", func() bool { return f.shown() >= 6144+1024 })
	f.ask(t, 256)
	f.may(t)
	vmEventually(t, "what the session is shown at the least", func() bool { return f.shown() < 4096+128 })
	k.releaseNow(t, id)
	k.s.admitTick()
	if f.shown() < 4096 {
		t.Fatalf("a VM whose session has just left shows %d MiB", f.shown())
	}
	moveClock(t, time.Hour)
	k.s.admitTick()
	vmEventually(t, "a VM at rest unplugged", func() bool { return f.shown() == 1600 })
	k.session(t, "s2", "ath_a", "vlt_a1", nil)
	if f.shown() < 4096 {
		t.Fatalf("a session joined a VM at rest that shows it %d MiB", f.shown())
	}
}

func TestAVMWithALateMemoryAPIAnswerKeepsItsSession(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	id, _ := k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	f.may(t)
	var attempts atomic.Int32
	f.set(func(f *fakeVM) {
		f.on = func(what string) error {
			if strings.HasPrefix(what, "plug ") && attempts.Add(1) == 1 {
				return context.DeadlineExceeded
			}
			return nil
		}
	})
	f.ask(t, 6144)
	f.may(t)
	vmEventually(t, "the memory request to succeed or the VM to end", func() bool {
		return f.shown() >= 6144+1024 || f.ended()
	})
	if n := attempts.Load(); n < 2 || f.ended() {
		t.Fatalf("after %d memory requests the VM ended: %t", n, f.ended())
	}
	k.releaseNow(t, id)
}

// A session's program starts once the memory it is to see is there, since
// what sizes itself by the memory it sees (node's heap) does so once.
func TestASessionStartsOnceItsMemoryIsThere(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.guest.slowPlug = 20
	seen := 0
	k.guest.answer = func(f *fakeVM, req map[string]any) ([]any, bool) {
		if req["type"] == protocol.TypeSpawn {
			seen = f.shown()
		}
		return nil, false
	}
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	if seen < 4096 {
		t.Fatalf("the session's program starts with %d MiB to see", seen)
	}
}

// A guest that has not plugged its memory in time still runs its session.
func TestASessionStartsThoughItsVMPlugsNothing(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.guest.noPlug = true
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
}

// One person's growth in a full pool ends another's VM at rest, and takes
// nothing from one with a session.
func TestAVMAtRestGivesWayToAnothersGrowth(t *testing.T) {
	idleFor(t, time.Hour)
	k := newVMKeeper(t)
	k.s.ledger = admission.New(2700*mib, false)
	for _, a := range []string{"a", "b", "c"} {
		k.disk(t, "ath_"+a, "vlt_"+a+"1")
	}
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	rests, _ := k.session(t, "s2", "ath_b", "vlt_b1", nil)
	k.session(t, "s3", "ath_c", "vlt_c1", nil)
	k.releaseNow(t, rests)
	vms := k.guest.booted()
	grows, idle, busy := vms[0], vms[1], vms[2]
	before := grows.may(t)
	grows.ask(t, 1600)
	partly := grows.may(t)
	if partly <= before || partly >= 1600 {
		t.Fatalf("a VM that held %d MiB asked for 1600 with some free and may hold %d", before, partly)
	}
	grows.ask(t, 1600)
	if got := grows.may(t); got != 1600 || !idle.ended() {
		t.Fatalf("the VM may hold %d MiB, the one at rest ended: %t", got, idle.ended())
	}
	if busy.ended() {
		t.Fatal("a VM with a session gave way")
	}
}

// bounding has s bound its pool by slow, and answers what ends that and
// waits for it.
func bounding(t *testing.T, s *server, slow func(bytes uint64) error) (end func()) {
	t.Helper()
	s.slow, s.held = slow, make(chan struct{}, 1)
	stop, over := make(chan struct{}), make(chan struct{})
	go func() { s.slowPool(stop); close(over) }()
	end = sync.OnceFunc(func() { close(stop); <-over })
	t.Cleanup(end)
	return end
}

// The pool's bound follows what a VM is let hold, and then what it holds.
func TestThePoolsBoundFollowsWhatItsVMsMayHoldAndHold(t *testing.T) {
	k := newVMKeeper(t)
	const work = 3000 * mib
	k.s.ledger = admission.New(work, false)
	var bound atomic.Uint64
	bounding(t, k.s, func(bytes uint64) error { bound.Store(bytes); return nil })
	is := func(when string, want uint64) {
		t.Helper()
		vmEventually(t, when, func() bool { return bound.Load() == want })
	}
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	f.may(t)
	is("the bound of a pool that holds little", work-admission.GrowSpareBytes)
	f.ask(t, 2900)
	f.may(t)
	is("the bound once a VM is let hold all but the spare", work)
	f.mu.Lock()
	f.used = 500 * mib
	f.mu.Unlock()
	k.s.read()()
	is("the bound once the VM is read to have taken little of it", work-admission.GrowSpareBytes)
}

// slowVM is a VM whose group's reading, once taken, is held.
type slowVM struct {
	guestVM
	afterRead func()
}

func (v slowVM) Used() (cgroup.Use, error) {
	use, err := v.guestVM.Used()
	v.afterRead()
	return use, err
}

// A reading begun before a VM was let hold more says nothing of what it
// takes of that: the pool's bound stays where the grant put it.
func TestAReadingBegunBeforeAGrantDoesNotUndoIt(t *testing.T) {
	k := newVMKeeper(t)
	const work = 3000 * mib
	k.s.ledger = admission.New(work, false)
	taken, let := make(chan struct{}, 1), make(chan struct{})
	boot := k.s.bootVM
	k.s.bootVM = func(b vmBoot) (guestVM, error) {
		v, err := boot(b)
		return slowVM{v, func() { taken <- struct{}{}; <-let }}, err
	}
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	f.may(t)
	read := k.s.read()
	<-taken
	f.ask(t, 2900)
	f.may(t)
	close(let)
	read()
	k.s.mu.Lock()
	defer k.s.mu.Unlock()
	if got := k.s.ledger.SlowAt(); got != work {
		t.Fatalf("a VM let hold all but the spare: the pool is slowed beyond %d MiB, want %d", got/mib, work/mib)
	}
}

// A write of the pool's bound that does not come back holds up no VM's
// answer and no reading, and what changed meanwhile is one write after it.
func TestAWriteOfThePoolsBoundThatBlocksHoldsUpNoOne(t *testing.T) {
	k := newVMKeeper(t)
	const work = 3000 * mib
	k.s.ledger = admission.New(work, false)
	writes, let := make(chan uint64, 1000), make(chan struct{})
	end := bounding(t, k.s, func(bytes uint64) error { writes <- bytes; <-let; return nil })
	free := sync.OnceFunc(func() { close(let) })
	t.Cleanup(free)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	f.may(t)
	vmEventually(t, "a write", func() bool { return len(writes) > 0 })
	<-writes
	running := runtime.NumGoroutine()
	for i := range 50 {
		f.ask(t, 2000+i*16)
		f.may(t)
		read := make(chan struct{})
		go func() { k.s.read()(); close(read) }()
		select {
		case <-read:
		case <-time.After(5 * time.Second):
			t.Fatal("a reading waits for the write")
		}
	}
	if now := runtime.NumGoroutine(); now > running+25 {
		t.Fatalf("behind one write %d goroutines became %d", running, now)
	}
	f.ask(t, 2900)
	f.may(t)
	free()
	vmEventually(t, "the write of what changed meanwhile", func() bool { return len(writes) > 0 })
	end()
	if got := <-writes; got != work || len(writes) > 0 {
		t.Fatalf("after it the pool is slowed beyond %d MiB, want %d, and %d writes follow", got/mib, work/mib, len(writes))
	}
}

// Where the pool's bound cannot be written for a while it is said once, and
// written as soon as it can be.
func TestAPoolWhoseBoundCannotBeWrittenIsTriedAgain(t *testing.T) {
	log := &lockedLog{}
	s := &server{ledger: admission.New(testWork, false), log: logx.NewWriter(log, "cyfr-locus", false)}
	tried, tries, wrote := make(chan struct{}), 0, uint64(0)
	end := bounding(t, s, func(bytes uint64) error {
		defer func() { tried <- struct{}{} }()
		if tries++; tries <= 2 || tries == 4 {
			return unix.ENOMEM
		}
		wrote = bytes
		return nil
	})
	for try := 1; try <= 5; try++ {
		if try == 4 {
			s.mu.Lock()
			s.ledger = admission.New(testWork/2, false)
			s.mu.Unlock()
		}
		s.heldChanged()
		select {
		case <-tried:
		case <-time.After(5 * time.Second):
			t.Fatalf("try %d never came", try)
		}
	}
	end()
	if want := s.ledger.SlowAt(); wrote != want {
		t.Fatalf("the pool is slowed beyond %d, want %d", wrote, want)
	}
	if said := log.lines("is not followed"); len(said) != 2 {
		t.Fatalf("failed twice, for two tries and for one: said %d times: %q", len(said), said)
	}
}

// Only the host's keeper bounds a pool: a person's VM's, which is told its
// memory, leaves it to the guest's first process.
func TestAPersonsVMsKeeperBoundsNoPool(t *testing.T) {
	for _, c := range []struct {
		name string
		args []string
		want bool
	}{
		{"the host's", []string{"--role", vm.GuestPersonRoleSpec, "--pool", vm.GuestPersonPoolSpec}, true},
		{"a person's VM's", []string{"--role", vm.GuestPersonRoleSpec, "--pool", vm.GuestPersonPoolSpec, "--memory", "1073741824"}, false},
	} {
		cfg, err := ParseArgs(append(c.args, "--home-root", vm.GuestHomeRoot, "--kept-homes", vm.GuestKeptRoot+":"+vm.GuestKeptUIDs,
			"--guard", vm.GuestGuardControl, "--", vm.GuestAgent, "relay"))
		if err != nil {
			t.Fatal(err)
		}
		s, wrote := &server{cfg: cfg}, make(chan struct{}, 1)
		s.begin(admission.Sizes{Work: 1024 * mib, Rest: 1024 * mib}, false, func(uint64) error { wrote <- struct{}{}; return nil })
		s.heldChanged()
		stop, over := make(chan struct{}), make(chan struct{})
		go func() { s.slowPool(stop); close(over) }()
		got := false
		select {
		case <-wrote:
			got = true
		case <-over:
		case <-time.After(5 * time.Second):
			t.Fatalf("%s keeper neither bounds its pool nor is done with it", c.name)
		}
		if got != c.want {
			t.Fatalf("%s keeper bounds its pool: %t", c.name, got)
		}
		close(stop)
		<-over
	}
}

// A guest that no longer asks would hold what its keeper has given others:
// its VM ends, and its session is released.
func TestAVMWhoseMemoryIsNoLongerFollowedEnds(t *testing.T) {
	k := newVMKeeper(t)
	k.disk(t, "ath_a", "vlt_a1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	f := k.guest.booted()[0]
	f.may(t)
	f.mu.Lock()
	_ = f.memory.Close()
	f.mu.Unlock()
	k.expect(t, "released")
	if !f.ended() {
		t.Fatal("the VM lives on")
	}
}

// In one person's machine a session may hold all the machine's pool, as the
// memory is theirs alone, short of the pool's own bound, so its end there is
// told as its own; on a machine of many it may hold its share.
func TestASessionMayHoldAllOfItsPersonsMachine(t *testing.T) {
	k := newVMKeeper(t)
	k.s.wall = false
	bound := func(id string) float64 {
		k.s.handle(k.c, &protocol.Request{V: protocol.Version, Type: protocol.TypePlace, ID: id, Kind: "program", Athanor: "ath_a", Subject: "mcp_" + id})
		return k.expect(t, "placed")["memory_bytes"].(float64)
	}
	if got := bound("p1"); got >= float64(testWork) {
		t.Fatalf("on a machine of many a session may hold %v of %d", got, testWork)
	}
	k.s.cfg.Memory = testWork
	if got := bound("p2"); got >= float64(testWork) || got < float64(testWork-64*mib) {
		t.Fatalf("on its person's machine a session may hold %v of %d", got, uint64(testWork))
	}
}
