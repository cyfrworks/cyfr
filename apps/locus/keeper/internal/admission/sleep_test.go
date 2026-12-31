// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package admission

import (
	"slices"
	"testing"
	"time"
)

// A VM that may sleep does once nothing has come to it for SleepAfter, and not
// while something is at work in it, none waits in it, or it may not.
func TestAVMMaySleepOnceItIsLeftAlone(t *testing.T) {
	l := New(4096*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	after := SleepAfter.Seconds()
	is := func(when string, s float64, want bool) {
		t.Helper()
		if got := l.MaySleep(m, at(s)); got != want {
			t.Fatalf("%s the VM may sleep: %t", when, got)
		}
	}
	is("not said to,", 5+after, false)
	l.Sleeps(m, true)
	is("just short of the time,", 4.9+after, false)
	is("at the time,", 5+after, true)
	l.Stir(m, at(100))
	is("stirred since,", 5+after, false)
	is("left alone since,", 100+after, true)
	l.Rest(waits, false, at(300))
	is("with a program at work,", 900, false)
	l.Rest(waits, true, at(900))
	l.Drop(waits, at(901))
	is("with no session in it,", 2000, false)
}

// Where another's start needs its room, a VM that may sleep is asked itself, at
// once, and none of its programs to end; one that may not has them asked.
func TestAVMThatMaySleepGivesWayWhole(t *testing.T) {
	for _, may := range []bool{true, false} {
		l := New(2048*mib, false)
		m, waits := resting(t, l, "ath_a", 5, 1900*mib)
		l.Sleeps(m, may)
		start := session("ath_b", "q1")
		ev := l.Place(start, at(20))
		if !may {
			gaveWay(t, ev, waits)
			continue
		}
		gaveWay(t, ev, m)
		if !l.MaySleep(m, at(20)) {
			t.Fatal("asked to give way, it may not sleep")
		}
		admitted(t, l.Slept(m, 900*mib, at(24)), start)
		if got := used(l, 24); got != 384*mib {
			t.Fatalf("with the VM asleep the pool holds %d MiB, want the start's", got/mib)
		}
		l.Read(m, 1900*mib, false, 0, at(24.5))
		l.Read(waits, 200*mib, false, 0, at(24.5))
		if got := used(l, 25); got != 384*mib {
			t.Fatalf("a reading begun before it slept charges it %d MiB", got/mib)
		}
		gaveWay(t, l.Tick(at(26)))
	}
}

// A VM that was not put to sleep when it was to be has its programs asked to end
// for another's start, whatever its guest or its balloon stirs, until work comes
// to it: a program at work, a start or a folder's operation.
func TestAVMNotPutToSleepIsNotTriedAgainBeforeItHasWork(t *testing.T) {
	for name, work := range map[string]func(l *Ledger, m, waits *Entry){
		"its program at work": func(l *Ledger, _, waits *Entry) { l.Rest(waits, false, at(40)); l.Rest(waits, true, at(41)) },
		"a folder's":          func(l *Ledger, m, _ *Entry) { l.Hold(m, at(40)); l.LetGo(m, at(41)) },
		"a line":              func(l *Ledger, m, _ *Entry) { l.Comes(m, at(40)) },
	} {
		l := New(2048*mib, false)
		m, waits := resting(t, l, "ath_a", 5, 1900*mib)
		l.Sleeps(m, true)
		start := session("ath_b", "q1")
		gaveWay(t, l.Place(start, at(6)), m)
		l.NotSlept(m)
		l.Stir(m, at(7))
		if l.MaySleep(m, at(7)) || l.MaySleep(m, at(5+2*SleepAfter.Seconds())) {
			t.Fatalf("%s: it is tried again with no work come to it", name)
		}
		l.Read(m, 1900*mib, false, 0, at(7.5))
		gaveWay(t, l.Tick(at(8)), waits)
		l.Drop(start, at(9))
		work(l, m, waits)
		if !l.MaySleep(m, at(41+SleepAfter.Seconds())) {
			t.Fatalf("%s: it is never tried again", name)
		}
	}
}

// A VM asleep waits for all it takes to run before it runs, in its turn among
// the starts, though work came to it; it holds that from then on, and is
// refused at a start's wait where there is none.
func TestAVMAsleepWaitsForItsRoomBeforeItWakes(t *testing.T) {
	l := New(2048*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	l.Slept(m, 900*mib, at(200))
	other := session("ath_b", "q1")
	spawned(t, l, other, 201, 1500*mib)
	l.Read(other, 1500*mib, false, 0, at(212))
	l.Rest(waits, false, at(212))
	if got := used(l, 212); got != 1500*mib {
		t.Fatalf("work came to a VM asleep and the pool holds %d MiB: it has no room yet", got/mib)
	}
	if ev := l.Wake(m, at(212)); len(ev.Admitted)+len(ev.Refused) != 0 {
		t.Fatalf("a wake with 548 MiB free of 900: %+v", ev)
	}
	if ev := l.Wake(m, at(212)); len(ev.Admitted) != 0 || len(l.waiting) != 1 {
		t.Fatal("asked twice, it waits twice")
	}
	l.Read(other, 1000*mib, false, 0, at(213))
	admitted(t, l.Tick(at(213)), m)
	if got := used(l, 213); got != 1900*mib {
		t.Fatalf("with its room the pool holds %d MiB, want its 900 beside the other's 1000", got/mib)
	}
	// It loads for longer than an allowance's time, and holds it all the while.
	l.Read(other, 1000*mib, false, 0, at(240))
	if got := used(l, 240); got != 1900*mib {
		t.Fatalf("not yet running the pool holds %d MiB for it", got/mib)
	}
	l.Woke(m, at(240))
	l.Read(m, 300*mib, false, 0, at(241))
	if got := used(l, 241); got != 1900*mib {
		t.Fatalf("just running the pool holds %d MiB", got/mib)
	}
	l.Restored(m, at(242))
	l.Read(m, 300*mib, false, 0, at(251))
	l.Read(other, 1000*mib, false, 0, at(251))
	if got := used(l, 251); got != 1300*mib {
		t.Fatalf("past its time the pool holds %d MiB, want what both are read at", got/mib)
	}

	l.Slept(m, 1200*mib, at(300))
	l.Read(other, 1000*mib, false, 0, at(301))
	l.Wake(m, at(301))
	l.Read(other, 1000*mib, false, 0, at(301+RoomWait.Seconds()))
	ev := l.Tick(at(301 + RoomWait.Seconds()))
	if len(ev.Refused) != 1 || ev.Refused[0].Entry != m || ev.Refused[0].Held.Need != 1200*mib {
		t.Fatalf("with no room by a start's wait: %+v", ev)
	}
	if len(l.waiting) != 0 {
		t.Fatal("refused, it waits on")
	}
}

// A start in a VM asleep waits for what the VM takes to run beside its own, and
// has the VM wake with it: a wake already asked is granted with it.
func TestAStartInAVMAsleepWaitsForBoth(t *testing.T) {
	l := New(2048*mib, false)
	m, _ := resting(t, l, "ath_a", 5, 1000*mib)
	l.Slept(m, 900*mib, at(200))
	other := session("ath_b", "q1")
	spawned(t, l, other, 201, 1000*mib)
	l.Read(other, 1000*mib, false, 0, at(212))
	start := inVM(m, "p2")
	if ev := l.Place(start, at(212)); len(ev.Admitted)+len(ev.Refused) != 0 {
		t.Fatalf("with 1048 MiB free of 1284: %+v", ev)
	}
	l.Read(other, 700*mib, false, 0, at(213))
	ev := l.Wake(m, at(213))
	if !slices.Equal(ev.Admitted, []*Entry{start, m}) {
		t.Fatalf("with room for both: %+v", ev)
	}
	if got := used(l, 213); got != (700+900+384)*mib {
		t.Fatalf("the pool holds %d MiB", got/mib)
	}
}

// A VM asleep counts nothing, and what it used before and after it slept is
// counted once: a new VMM's processor time begins at nothing.
func TestSleepIsCountedAsNothing(t *testing.T) {
	l := New(4096*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	sum := func(s float64) (bytes, mibMs, cpu uint64) {
		for _, c := range l.Report("backends", 0, nil, at(s)).Counters {
			bytes, mibMs, cpu = bytes+c.Bytes, mibMs+c.MiBMs, cpu+c.CPUMs
		}
		return bytes, mibMs, cpu
	}
	l.Read(waits, 0, false, 0, at(20))
	l.Read(m, 1000*mib, false, 0, at(20))
	_, startMs, startCPU := sum(20)
	l.Read(m, 1000*mib, false, 4000, at(21))
	l.Slept(m, 900*mib, at(21))
	bytes, mibMs, cpu := sum(21 + time.Hour.Seconds())
	if bytes != 0 || mibMs-startMs != 1000*1000 || cpu-startCPU != 4 {
		t.Fatalf("an hour asleep counts %d bytes, %d MiB-ms and %d ms of processor time", bytes, mibMs-startMs, cpu-startCPU)
	}
	admitted(t, l.Wake(m, at(4000)), m)
	l.Woke(m, at(4001))
	l.Read(m, 500*mib, false, 3000, at(4002))
	l.Read(m, 500*mib, false, 6000, at(4003))
	_, mibMs, _ = sum(4003)
	if mibMs-startMs != 1500*1000 {
		t.Fatalf("a second after its wake %d MiB-ms are counted, want the second's at 500 beside the 1000 before", mibMs-startMs)
	}
	l.Restored(m, at(4003))
	l.Drop(waits, at(4004))
	l.Drop(m, at(4004))
	if _, _, cpu = sum(4004); cpu-startCPU != 10 {
		t.Fatalf("%d ms of processor time are counted, want 4 before and 6 after", cpu-startCPU)
	}
}

// A reading begun before the VM slept says nothing of the one that runs since,
// however late it comes: not its bytes, nor its processor time, which that one's
// group counts from nothing.
func TestAReadingFromBeforeASleepIsNoneOfTheNextVMMs(t *testing.T) {
	l := New(4096*mib, false)
	m, _ := resting(t, l, "ath_a", 5, 1000*mib)
	before := l.Sample(m)
	l.Slept(m, 900*mib, at(200))
	l.Stir(m, at(210))
	l.Wake(m, at(210))
	l.Woke(m, at(211))
	l.Restored(m, at(212))
	l.Read(m, 300*mib, false, 5_000, at(230))
	charged, seen := used(l, 230), m.cpuSeen
	l.ReadSample(m, before, 1000*mib, false, 9_000_000, at(231))
	if got := used(l, 231); got != charged || m.cpuSeen != seen {
		t.Fatalf("it is charged %d MiB of %d, its processor time %d of %d", got/mib, charged/mib, m.cpuSeen, seen)
	}
}
