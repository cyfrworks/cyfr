// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"fmt"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/vm"
)

const (
	mib = uint64(1) << 20
	gib = 1024 * mib
)

// at is a machine of total memory whose programs hold group, and all else
// 100 MiB.
func at(total, group uint64) held {
	return held{total: total, free: total - group - 100*mib, group: group}
}

// machine is one of 8 GiB that may hold room.
func machine(room uint64) *memory { return &memory{ceiling: 8 * gib, reserved: 100 * mib, room: room} }

// A program that nears what its machine may hold is slowed no longer than
// this process takes to wake: it is let on to all the machine may hold,
// more is asked for, and nothing is stopped while the host has not
// answered, however far past it the program is.
func TestAProgramIsNotStoppedWhileMoreIsAskedFor(t *testing.T) {
	m := machine(1 * gib)
	calm, ask, _ := m.step(at(4*gib, 400*mib), false)
	if ask != 0 || calm.high != 400*mib+alarmAhead {
		t.Fatalf("a program far from the bound: high %d MiB, an ask of %d", calm.high/mib, ask/mib)
	}
	for _, group := range []uint64{800 * mib, 2 * gib} {
		m := machine(1 * gib)
		b, ask, _ := m.step(at(4*gib, group), false)
		if b.high != 1*gib-100*mib {
			t.Fatalf("at %d MiB: high %d MiB, want all it may hold", group/mib, b.high/mib)
		}
		if b.max < 3*gib {
			t.Fatalf("at %d MiB a program is stopped at %d", group/mib, b.max/mib)
		}
		if used := group + 100*mib; ask < used+askAhead {
			t.Fatalf("at %d MiB used it asks for %d", used/mib, ask/mib)
		}
	}
}

// The files a program reads and writes are nothing its machine asks for:
// the kernel takes their cache back at the alarm, which they do not lift,
// whether the machine may hold little more or all it ever can.
func TestAMachineAsksNothingForFiles(t *testing.T) {
	for _, room := range []uint64{1 * gib, 8 * gib} {
		m := machine(room)
		h := at(8*gib-100*mib, 6*gib)
		h.cache = 6*gib - 400*mib
		b, ask, plugging := m.step(h, false)
		if ask != 0 || plugging || b.high != 400*mib+alarmAhead {
			t.Fatalf("letting it hold %d MiB: 5.6 GiB of files beside a program of 400 MiB: an ask of %d MiB, waits %t, the alarm at %d MiB",
				room/mib, ask/mib, plugging, b.high/mib)
		}
	}
}

// One ask stands at a time, and never beyond the ceiling.
func TestAnAskIsMadeOnceAndNeverPastTheCeiling(t *testing.T) {
	m := machine(7 * gib)
	if _, ask, _ := m.step(at(8*gib, 7*gib), false); ask != 8*gib {
		t.Fatalf("near the ceiling it asks for %d MiB", ask/mib)
	}
	if _, ask, _ := m.step(at(8*gib, 7*gib), true); ask != 0 {
		t.Fatal("it asked again before it was answered")
	}
}

// Where the host has no more, the machine is held to what it could hold
// already and nothing it holds is taken; it asks again each second, and is
// held so no longer once it is given more or no longer needs it.
func TestAMachineRefusedMoreIsHeldToWhatItCouldHold(t *testing.T) {
	refused := func() *memory {
		m := machine(1 * gib)
		h := at(4*gib, 900*mib)
		m.step(h, false)
		m.answered(1*gib, h)
		return m
	}
	m := refused()
	if b, ask, _ := m.step(at(4*gib, 900*mib), false); b.max != 1*gib-100*mib || ask != 0 {
		t.Fatalf("refused: stopped at %d MiB, an ask of %d", b.max/mib, ask/mib)
	}
	if _, ask, _ := m.step(at(4*gib, 900*mib), true); ask == 0 {
		t.Fatal("it did not ask again after a second")
	}
	m.answered(2*gib, at(4*gib, 900*mib))
	if b, _, _ := m.step(at(4*gib, 900*mib), false); b.max < 3*gib {
		t.Fatalf("given more it is still stopped at %d MiB", b.max/mib)
	}
	m = refused()
	if b, _, _ := m.step(at(4*gib, 300*mib), false); b.max < 3*gib {
		t.Fatalf("its programs grown small it is still stopped at %d MiB", b.max/mib)
	}
	// Free pages on their way to the host are neither free nor held.
	m = refused()
	reporting := at(4*gib, 900*mib)
	reporting.free -= 128 * mib
	if b, _, _ := m.step(reporting, false); b.max < 900*mib {
		t.Fatalf("while free pages are reported a program holding 900 MiB is stopped at %d", b.max/mib)
	}
	// It may hold more than it was let when it is refused.
	m = machine(1 * gib)
	h := at(4*gib, 2*gib)
	m.step(h, false)
	m.answered(1*gib, h)
	if b, _, _ := m.step(h, false); b.max < h.group {
		t.Fatalf("a refusal takes what is held: %d MiB of %d", b.max/mib, h.group/mib)
	}
}

// refused is a second at which the host refuses m, that holds h, again.
func refused(m *memory, h held) bounds {
	m.step(h, true)
	m.answered(m.room, h)
	b, _, _ := m.step(h, false)
	return b
}

// A program that grows by less in a second than a refusal leaves it is
// stopped at what its machine may hold all the same, and one past that when
// it is first refused, at 16 MiB more than it held then.
func TestAProgramThatGrowsSlowlyIsStoppedAtWhatItsMachineMayHold(t *testing.T) {
	for _, c := range []struct{ from, most uint64 }{{800, 924}, {1200, 1216}} {
		m := machine(1 * gib)
		group, second := c.from*mib, 0
		for ; group <= refused(m, at(4*gib, group)).max; group += 8 * mib {
			if second++; second > 60 {
				t.Fatalf("refused for %d s a program grew from %d to %d MiB, its machine's part %d", second, c.from, group/mib, c.most)
			}
		}
		if got := m.wall; got != c.most*mib || group < c.most*mib {
			t.Fatalf("from %d MiB it is stopped at %d, holding %d; want %d", c.from, got/mib, group/mib, c.most)
		}
	}
}

// Refused while free pages on their way to the host read as held, a program
// is held to what its machine may hold from the next refusal on.
func TestAWallSetWhileFreePagesAreReportedIsPutRight(t *testing.T) {
	m, h := machine(1*gib), at(4*gib, 780*mib)
	reporting := h
	reporting.free -= 128 * mib
	if b := refused(m, reporting); b.max < h.group || b.max >= 924*mib {
		t.Fatalf("free pages reported: a program of 780 MiB is stopped at %d", b.max/mib)
	}
	if b := refused(m, h); b.max != 924*mib {
		t.Fatalf("a second later a program that may hold 924 MiB is stopped at %d", b.max/mib)
	}
}

// Where the host has no more, files are slowed at what the machine may hold,
// however often it is refused, and no program is ended for them; once their
// cache has given way the programs are held as they are without files.
func TestAMachineRefusedMoreSlowsItsFiles(t *testing.T) {
	m := machine(1 * gib)
	h := at(4*gib, 924*mib)
	h.cache = 180 * mib
	for second := range 10 {
		b, ask, _ := m.step(h, true)
		if b.high != 1*gib-100*mib || b.max < 3*gib || ask == 0 {
			t.Fatalf("refused for %d s: slowed at %d MiB, stopped at %d, an ask of %d", second, b.high/mib, b.max/mib, ask/mib)
		}
		// Slowed is not stopped: it holds a little more each time.
		h.group, h.free, h.cache = h.group+8*mib, h.free-8*mib, h.cache+8*mib
		m.answered(1*gib, h)
	}
	h = at(4*gib, 940*mib)
	h.cache = 10 * mib
	m.step(h, true)
	m.answered(1*gib, h)
	if b, _, _ := m.step(h, false); b.high != unbounded || b.max != 948*mib {
		t.Fatalf("its files gone, its programs are slowed at %d MiB and stopped at %d", b.high/mib, b.max/mib)
	}
}

// What programs no longer hold is given back once it has lain unused for
// three seconds, less what the next ones may take at once.
func TestWhatLiesUnusedIsGivenBack(t *testing.T) {
	m := machine(6 * gib)
	h := at(8*gib, 500*mib)
	for second := 1; ; second++ {
		_, ask, _ := m.step(h, true)
		if second < calmTicks && ask != 0 {
			t.Fatalf("given back after %d s", second)
		}
		if second == calmTicks {
			if ask != 1024*mib {
				t.Fatalf("it asks to hold %d MiB, using 600", ask/mib)
			}
			break
		}
	}
	m.answered(1024*mib, h)
	for i := 0; i < 2*calmTicks; i++ {
		if _, ask, _ := m.step(h, true); ask != 0 {
			t.Fatalf("at rest it asks again, for %d MiB", ask/mib)
		}
	}
}

// Programs wait for memory they may hold and the host has not yet plugged,
// slowed short of the last of what is there.
func TestProgramsWaitForWhatIsNotYetPlugged(t *testing.T) {
	m := machine(6 * gib)
	b, _, plugging := m.step(at(4*gib, 3700*mib), false)
	if !plugging || b.high+100*mib >= 4*gib-128*mib || b.max+100*mib != 4*gib-64*mib {
		t.Fatalf("near the last of what is plugged: waits %t, high %d MiB, max %d", plugging, b.high/mib, b.max/mib)
	}
	whole := machine(8 * gib)
	if b, _, plugging := whole.step(at(8*gib-100*mib, 7*gib), false); plugging || b.high != 7*gib+alarmAhead {
		t.Fatalf("with all its memory plugged it waits %t, high %d", plugging, b.high)
	}
}

// Near its ceiling, all its memory plugged, a machine's programs are held to
// what it may hold and no less: one between the two would be slowed with
// nothing asked for.
func TestAMachineNearItsCeilingIsSlowedOnlyWhereItAsks(t *testing.T) {
	for used := 5 * gib; used < 8*gib-300*mib; used += 16 * mib {
		m := machine(8*gib - 256*mib)
		b, ask, _ := m.step(at(8*gib-100*mib, used-100*mib), false)
		if b.high+100*mib < used && ask == 0 {
			t.Fatalf("holding %d MiB of %d its programs are slowed at %d and nothing is asked", used/mib, m.room/mib, b.high/mib)
		}
	}
}

// What the kernel sized by the memory it booted with it has by the ceiling.
func TestTheKernelsLimitsFollowTheCeiling(t *testing.T) {
	if got, err := scaled("11962\n", 1536*mib, 8*gib); err != nil || got != "63797" {
		t.Fatalf("%q %v", got, err)
	}
	if got, err := scaled("17000\t22000\t34000\n", 2*gib, 8*gib); err != nil || got != "68000 88000 136000" {
		t.Fatalf("%q %v", got, err)
	}
}

// meminfoWith is a guest's /proc/meminfo of 1600 MiB, 1000 of them free but
// for what its balloon holds.
func meminfoWith(balloon uint64) []byte {
	return fmt.Appendf(nil, "MemTotal: %d kB\nMemFree: %d kB\nBuffers: 0 kB\nCached: 51200 kB\nMapped: 20480 kB\nShmem: 0 kB\nBalloon: %d kB\n",
		1600*mib>>10, (1000*mib-balloon)>>10, balloon>>10)
}

// What the balloon takes is no memory the machine's programs hold: nothing
// more is asked of the host for it, and none of it is counted as plugged.
func TestWhatTheBalloonHoldsIsNotAskedForAgain(t *testing.T) {
	var before held
	for _, balloon := range []uint64{0, 512 * mib} {
		h, err := heldOf(meminfoWith(balloon), 400*mib)
		if err != nil {
			t.Fatal(err)
		}
		if h.total != 1600*mib-balloon || h.used() != 600*mib {
			t.Fatalf("with %d MiB in the balloon the machine has %d MiB and holds %d", balloon/mib, h.total/mib, h.used()/mib)
		}
		if balloon == 0 {
			before = h
		} else if h.needs() != before.needs() {
			t.Fatalf("its programs need %d MiB, and %d with a full balloon", before.needs()/mib, h.needs()/mib)
		}
		m := machine(1 * gib)
		if _, ask, plugging := m.step(h, true); ask != 0 || plugging {
			t.Fatalf("with %d MiB in the balloon it asks for %d MiB, waits for memory %t", balloon/mib, ask/mib, plugging)
		}
	}
	if _, err := heldOf([]byte("MemTotal: 1 kB\nMemFree: 1 kB\nBuffers: 0 kB\nCached: 0 kB\nMapped: 0 kB\nShmem: 0 kB\n"), 0); err == nil {
		t.Fatal("a kernel that does not say what its balloon holds was read")
	}
}

// The host tells a guest that runs from one whose word stands still by this.
func TestAFaultIsCounted(t *testing.T) {
	faults := func() int64 {
		var u unix.Rusage
		if err := unix.Getrusage(unix.RUSAGE_SELF, &u); err != nil {
			t.Fatal(err)
		}
		return u.Minflt
	}
	for range 3 {
		before := faults()
		if err := fault(); err != nil {
			t.Fatal(err)
		}
		if faults() == before {
			t.Fatal("no minor fault was counted")
		}
	}
}

// Under a balloon, programs that hold less than the machine may are slowed,
// with nothing asked of the host, once less is free than vm.GuestFree: the
// host goes by that bound to give the balloon back before it.
func TestProgramsUnderABalloonAreSlowedAtTheHostsBound(t *testing.T) {
	for _, balloon := range []uint64{0, 640 * mib} {
		has := 1500*mib - balloon
		for _, c := range []struct {
			free   uint64
			slowed bool
		}{{vm.GuestFree(has), false}, {vm.GuestFree(has) - mib, true}} {
			m := machine(4 * gib)
			_, ask, plugging := m.step(held{total: has, free: c.free, group: has - c.free - 100*mib}, false)
			if plugging != c.slowed || ask != 0 {
				t.Fatalf("with %d MiB in the balloon and %d free: waits for memory %t, asks for %d", balloon/mib, c.free/mib, plugging, ask/mib)
			}
		}
	}
}
