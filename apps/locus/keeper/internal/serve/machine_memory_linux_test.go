// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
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
	plugged, _ := f.Plugged()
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

// A VM's VMM is slowed beyond what the VM holds itself and its part of what
// no one holds, which follows both as they change.
func TestAVMMIsSlowedBeyondItsVMsPartOfWhatNoOneHolds(t *testing.T) {
	k := newVMKeeper(t)
	k.s.ledger = admission.New(3000*mib, false)
	k.disk(t, "ath_a", "vlt_a1")
	k.disk(t, "ath_b", "vlt_b1")
	k.session(t, "s1", "ath_a", "vlt_a1", nil)
	k.session(t, "s2", "ath_b", "vlt_b1", nil)
	vms := k.guest.booted()
	for _, c := range []struct{ a, b uint64 }{{300, 600}, {1200, 600}, {300, 2700}} {
		for i, holds := range []uint64{c.a, c.b} {
			vms[i].mu.Lock()
			vms[i].used = holds * mib
			vms[i].mu.Unlock()
		}
		k.s.read()()
		free := (3000 - c.a - c.b) / 3
		for i, holds := range []uint64{c.a, c.b} {
			vmEventually(t, "the VMM slowed beyond its VM's part", func() bool {
				vms[i].mu.Lock()
				defer vms[i].mu.Unlock()
				return vms[i].slowed == (holds+free)*mib
			})
		}
	}
}

// boundVM is a VM whose files are bounded by what use and slow say, its
// alarm opened by alarm.
type boundVM struct {
	*fakeVM
	use   func() (cgroup.Use, error)
	slow  func(bytes uint64) error
	alarm func() (*cgroup.Alarm, error)
}

func (v boundVM) Used() (cgroup.Use, error)     { return v.use() }
func (v boundVM) Slow(bytes uint64) error       { return v.slow(bytes) }
func (v boundVM) Alarm() (*cgroup.Alarm, error) { return v.alarm() }

// slowed runs slowWrites on a VM v makes of a fake one that holds 200 MiB,
// and answers that one, what the keeper logs and slowWrites' end.
func slowed(v func(f *fakeVM) guestVM) (*fakeVM, *lockedLog, <-chan struct{}) {
	f := &fakeVM{used: 200 * mib, done: make(chan struct{})}
	log, over := &lockedLog{}, make(chan struct{})
	s := &server{ledger: admission.New(1024*mib, false), log: logx.NewWriter(log, "cyfr-locus", false)}
	m := &machine{entry: admission.NewMachine("backends", "ath_a", nil), vm: v(f)}
	s.ledger.Place(m.entry, time.Now())
	go func() {
		s.slowWrites(m)
		close(over)
	}()
	return f, log, over
}

// A VM whose files cannot be bounded for a while, the bound's write or the
// alarm failing, lives on: it is said once, and the VM is bounded and
// followed again as soon as it can be.
func TestAVMWhoseFilesCannotBeBoundedLivesOn(t *testing.T) {
	for name, fails := range map[string]struct{ slow, alarm bool }{"the bound": {slow: true}, "the alarm": {alarm: true}} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			var tries atomic.Int32
			broken := func(it bool) error {
				if it && tries.Add(1) <= 2 {
					return unix.ENOMEM
				}
				return nil
			}
			bounded := make(chan struct{}, 16)
			f, log, over := slowed(func(f *fakeVM) guestVM {
				return boundVM{fakeVM: f, use: f.Used, slow: func(uint64) error {
					err := broken(fails.slow)
					if err == nil && (fails.slow || tries.Load() > 2) {
						bounded <- struct{}{}
					}
					return err
				}, alarm: func() (*cgroup.Alarm, error) {
					if err := broken(fails.alarm); err != nil {
						return nil, err
					}
					return f.Alarm()
				}}
			})
			select {
			case <-bounded:
			case <-over:
				t.Fatal("a VM whose files could not be bounded is followed no more")
			case <-time.After(20 * time.Second):
				t.Fatal("the VM's files are not bounded once they can be")
			}
			if f.ended() {
				t.Fatal("the VM was ended")
			}
			f.end(vm.EndOwnExit, cgroup.NotKilled)
			<-over
			if said := log.lines("is not followed"); len(said) != 1 {
				t.Fatalf("said %d times: %q", len(said), said)
			}
		})
	}
}

// A VM that ends while it is read is not bounded after: its group's name may
// be another VM's by then.
func TestAVMThatEndedAsItWasReadIsNotBounded(t *testing.T) {
	reading, read := make(chan struct{}), make(chan struct{})
	var bounded atomic.Int32
	f, _, over := slowed(func(f *fakeVM) guestVM {
		return boundVM{fakeVM: f, alarm: f.Alarm, use: func() (cgroup.Use, error) {
			close(reading)
			<-read
			return f.Used()
		}, slow: func(uint64) error {
			bounded.Add(1)
			return nil
		}}
	})
	<-reading
	f.end(vm.EndOwnExit, cgroup.NotKilled)
	close(read)
	<-over
	if n := bounded.Load(); n != 0 {
		t.Fatalf("bounded %d times after its end", n)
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
