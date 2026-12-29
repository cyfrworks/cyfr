// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package admission

import (
	"slices"
	"testing"
)

// resting is a VM of athanor's read at bytes, past its start's time, whose
// one session waits since s.
func resting(t *testing.T, l *Ledger, athanor string, s float64, bytes uint64) (m, waits *Entry) {
	t.Helper()
	m = NewMachine("backends", athanor, "vm-"+athanor)
	waits = waiting(t, l, m, athanor, "p-"+athanor, s, 100*mib)
	l.Spawned(m, at(0))
	l.Read(m, bytes, false, 0, at(19.9))
	return m, waits
}

// A VM is quiet once QuietAfter has passed since its programs' last work and
// since anything came to it, and never while something is at work in it.
func TestAVMIsQuietOnceNothingHasComeToIt(t *testing.T) {
	quiet := QuietAfter.Seconds()
	l := New(4096*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	is := func(when string, s float64, want Phase) {
		t.Helper()
		if got := l.Phase(m, at(s)); got != want {
			t.Fatalf("%s the VM is in phase %d, want %d", when, got, want)
		}
	}
	is("just short of the time,", 4.9+quiet, Active)
	is("at rest for the time,", 5+quiet, Quiet)
	l.Stir(m, at(30))
	is("after a line to a program that waits on,", 29.9+quiet, Active)
	is("nothing having followed it,", 30+quiet, Quiet)
	l.Rest(waits, false, at(50))
	is("with a program at work,", 200, Active)
	l.Rest(waits, true, at(200))
	is("once it waits again,", 200+quiet, Quiet)
	l.Hold(m, at(230))
	is("held for a folder,", 300, Active)
	l.LetGo(m, at(300))
	is("let go,", 300+quiet, Quiet)
	l.Grow(m, m.Room()+64*mib, at(330))
	is("having asked for more,", 331, Active)
	l.Grow(m, m.Room()-64*mib, at(340))
	is("having given some back,", 330+quiet, Quiet)
	l.Ending(m, at(350))
	is("ending,", 351, Awaited)
}

// Nothing a VM is asked to give back is room for anyone: only its group's
// reading is.
func TestWhatAVMIsAskedForIsNoRoomUntilAReadingShowsIt(t *testing.T) {
	l := New(4096*mib, false)
	m, _ := resting(t, l, "ath_a", 5, 1000*mib)
	for _, lent := range []uint64{64 * mib, 512 * mib, 8192 * mib} {
		l.Lend(m, lent)
		if got := used(l, 21); got != 1000*mib {
			t.Fatalf("asked for %d MiB the VM is charged %d, want its reading", lent/mib, got/mib)
		}
	}
	l.Read(m, 600*mib, false, 0, at(22))
	if got := used(l, 22); got != 600*mib {
		t.Fatalf("read at 600 MiB it is charged %d", got/mib)
	}
	// A lesser reading, or none in time, frees nothing.
	l.Read(m, 300*mib, true, 0, at(23))
	if got := used(l, 23); got != 600*mib {
		t.Fatalf("read in part it is charged %d", got/mib)
	}
}

// What a VM gave back is its own again before work runs in it: charged from
// the moment the work comes, for as long as a start's allowance and until it
// has it all, beside what a start then takes, and no longer.
func TestAStirredVMHoldsWhatItGaveBack(t *testing.T) {
	l := New(4096*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	l.Lend(m, 512*mib)
	l.Read(m, 500*mib, false, 0, at(21))
	is := func(when string, s float64, want uint64) {
		t.Helper()
		if got := used(l, s); got != want {
			t.Fatalf("%s the VM is charged %d MiB, want %d", when, got/mib, want/mib)
		}
	}
	l.Rest(waits, false, at(22))
	is("at work again", 22, 1012*mib)
	if got := l.SlowAt(); got < 1012*mib {
		t.Fatalf("the pool is slowed at %d MiB, under what the VM may take at once", got/mib)
	}
	l.Read(m, 700*mib, false, 0, at(23))
	is("having taken some of it again", 23, 1012*mib)
	second := inVM(m, "p2")
	if ev := l.Place(second, at(24)); !slices.Equal(ev.Admitted, []*Entry{second}) {
		t.Fatalf("a second session: %+v", ev)
	}
	is("with a start beside it", 24, 1396*mib)
	l.Spawned(second, at(24))
	l.Read(m, 700*mib, false, 0, at(32))
	is("not yet given all of it", 32.5, 1396*mib)
	l.Restored(m, at(32.5))
	is("past the time and given it", 32.5, 1084*mib)
	l.Read(m, 700*mib, false, 0, at(35))
	is("past the start's time too", 35, 700*mib)
	// Quiet again, it is asked anew.
	l.Lend(m, 64*mib)
	l.Stir(m, at(60))
	l.Read(m, 700*mib, false, 0, at(60))
	is("stirred a second time", 60, 764*mib)
}

// A start in a VM that gave memory back waits for that too, before anything
// is given back there; it is refused for it no sooner than its wait.
func TestAStartWaitsForWhatItsVMGaveBack(t *testing.T) {
	l := New(2048*mib, false)
	m, _ := resting(t, l, "ath_a", 5, 1000*mib)
	l.Lend(m, 1800*mib)
	l.Read(m, 500*mib, false, 0, at(20))
	other := session("ath_b", "q1")
	spawned(t, l, other, 20, 100*mib)
	start := inVM(m, "p2")
	ev := l.Place(start, at(21))
	if len(ev.Admitted) != 0 || len(ev.Refused) != 0 {
		t.Fatalf("a start with no room for what its VM had: %+v", ev)
	}
	if got := l.Phase(m, at(21)); got != Awaited {
		t.Fatalf("while its start waits the VM is in phase %d, want %d", got, Awaited)
	}
	if got := used(l, 21); got != 884*mib {
		t.Fatalf("while its start waits the pool holds %d MiB", got/mib)
	}
	l.Lend(m, 512*mib)
	if ev := l.Tick(at(22)); !slices.Equal(ev.Admitted, []*Entry{start}) {
		t.Fatalf("with room for both: %+v", ev)
	}
	if got, want := l.Phase(m, at(22)), Active; got != want {
		t.Fatalf("its start admitted, the VM is in phase %d, want %d", got, want)
	}
	if got := l.charge(m, at(22)); got != 500*mib+512*mib+384*mib {
		t.Fatalf("its start admitted, the VM is charged %d MiB", got/mib)
	}
}

// The pool is pressed once work has waited for room without a break, and the
// longest at rest is the first asked.
func TestAPressedPoolTakesFromTheLongestAtRest(t *testing.T) {
	l := New(3000*mib, false)
	young, _ := resting(t, l, "ath_a", 9, 1000*mib)
	old, _ := resting(t, l, "ath_b", 5, 1000*mib)
	_, works := resting(t, l, "ath_c", 5, 900*mib)
	l.Rest(works, false, at(19))
	if got := l.LongestQuiet(at(24)); !slices.Equal(got, []*Entry{old, young}) {
		t.Fatalf("the quiet VMs are %v", got)
	}
	read := func(s float64) {
		for _, m := range []*Entry{young, old, works.Machine} {
			l.Read(m, 960*mib, false, 0, at(s))
		}
	}
	read(24)
	start := session("ath_d", "q1")
	l.Place(start, at(24))
	pressed := PressedAfter.Seconds()
	if l.Pressed(at(23.9 + pressed)) {
		t.Fatal("the pool is pressed by a start that has only just come")
	}
	read(24 + pressed)
	l.Tick(at(24 + pressed))
	if !l.Pressed(at(24 + pressed)) {
		t.Fatal("the pool is not pressed by a start that waits")
	}
	l.Drop(start, at(28))
	if l.Pressed(at(40)) {
		t.Fatal("the pool is pressed with nothing waiting")
	}
}

// Memory given back and taken again changes nothing of how it is counted: a
// person's MiB-milliseconds are their readings', and the processor time the
// VMM's.
func TestAVMsCountersAreItsReadingsAcrossWhatItGivesBack(t *testing.T) {
	l := New(4096*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	total := func(s float64) (mibMs, cpu uint64) {
		for _, c := range l.Report("backends", 0, nil, at(s)).Counters {
			mibMs, cpu = mibMs+c.MiBMs, cpu+c.CPUMs
		}
		return mibMs, cpu
	}
	s := 20.0
	var wantMs, usec uint64
	l.Read(waits, 0, false, 0, at(s))
	l.Read(m, 1000*mib, false, usec, at(s))
	mibMs, cpu := total(s)
	for range 3 {
		for _, step := range []struct{ lent, reading uint64 }{{64, 990}, {256, 700}, {512, 450}, {0, 450}, {0, 960}} {
			if step.lent == 0 {
				l.Stir(m, at(s))
			}
			l.Lend(m, step.lent*mib)
			if step.lent == 0 {
				l.Restored(m, at(s))
			}
			s++
			usec += 1500
			l.Read(m, step.reading*mib, false, usec, at(s))
			wantMs += step.reading * 1000
		}
	}
	gotMs, gotCPU := total(s)
	if gotMs-mibMs != wantMs {
		t.Fatalf("three cycles count %d MiB-ms, want their readings' %d", gotMs-mibMs, wantMs)
	}
	l.Drop(waits, at(s))
	l.Drop(m, at(s))
	if _, gotCPU = total(s); gotCPU-cpu != usec/1000 {
		t.Fatalf("three cycles count %d ms of processor time, want %d", gotCPU-cpu, usec/1000)
	}
}

// Work that comes to a VM something was taken of is not kept waiting by a
// start that waits for room beside it, nor by the time it takes: the VM is
// active until it has everything back, whether or not its balloon held any of
// it, and quiet again only after.
func TestAStirredVMIsActiveUntilItHasEverythingBack(t *testing.T) {
	for _, lent := range []uint64{0, 640 * mib} {
		l := New(1500*mib, false)
		m, _ := resting(t, l, "ath_a", 4, 1000*mib)
		l.Lend(m, lent)
		l.Read(m, 1200*mib, false, 0, at(20))
		start := inVM(m, "p2")
		if ev := l.Place(start, at(20)); len(ev.Admitted)+len(ev.Refused) != 0 {
			t.Fatalf("a start with no room: %+v", ev)
		}
		is := func(when string, s float64, want Phase) {
			t.Helper()
			if got := l.Phase(m, at(s)); got != want {
				t.Fatalf("with %d MiB lent, %s the VM is in phase %d, want %d", lent/mib, when, got, want)
			}
		}
		is("while the start alone waits", 20, Awaited)
		l.Stir(m, at(21))
		is("work having come beside it", 21, Active)
		is("QuietAfter later, the start waiting on", 21.5+QuietAfter.Seconds(), Active)
		late := 20 + RoomWait.Seconds()
		if ev := l.Tick(at(late)); len(ev.Refused) != 1 {
			t.Fatalf("the start is not refused at its wait: %+v", ev)
		}
		is("the start refused", late, Active)
		is("a minute after", late+60, Active)
		l.Restored(m, at(late+60))
		is("everything given back", late+60, Active)
		is("QuietAfter from then", late+60+QuietAfter.Seconds(), Quiet)
	}
}

// A reading that is lesser says less than the VM holds: what a refill, or a
// start, is held above is what the VM was charged before it, until a whole
// reading says otherwise.
func TestALesserReadingLowersNothingARefillIsHeldAbove(t *testing.T) {
	for _, start := range []bool{false, true} {
		l := New(2048*mib, false)
		m, waits := resting(t, l, "ath_a", 5, 1000*mib)
		took := uint64(640 * mib)
		if start {
			took = Allowance(Session)
		} else {
			l.Lend(m, took)
		}
		l.Read(m, 300*mib, true, 0, at(21))
		if start {
			second := inVM(m, "p2")
			admitted(t, l.Place(second, at(21)), second)
		} else {
			l.Rest(waits, false, at(21))
		}
		if got := used(l, 21); got != 1000*mib+took {
			t.Fatalf("start %t: a VM charged 1000 MiB that takes %d more is charged %d", start, took/mib, got/mib)
		}
		if b := build("ath_b"); !start {
			if ev := l.Place(b, at(21)); len(ev.Admitted) != 0 {
				t.Fatal("a build of 800 MiB is admitted beside 1640 in a pool of 2048")
			}
			l.Drop(b, at(21))
		}
		l.Read(m, 700*mib, false, 0, at(22))
		if got := used(l, 22); got != 700*mib+took {
			t.Fatalf("start %t: read whole at 700 MiB it is charged %d", start, got/mib)
		}
	}
}

func TestACompleteReadingDuringRefillKeepsRoomChargedForStarts(t *testing.T) {
	l := New(2048*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	l.Lend(m, 576*mib)
	l.Read(m, 450*mib, false, 0, at(20))
	l.Rest(waits, false, at(21))
	l.Read(m, 1400*mib, false, 0, at(22))
	l.Read(m, 600*mib, true, 0, at(23))

	first := inVM(m, "p2")
	admitted(t, l.Place(first, at(23)), first)
	second := inVM(m, "p3")
	if ev := l.Place(second, at(24)); len(ev.Admitted)+len(ev.Refused) != 0 {
		t.Fatalf("the second start should wait; got %+v with %d MiB charged", ev, used(l, 24)/mib)
	}
	if got := used(l, 24); got != (1400+384)*mib {
		t.Fatalf("the VM with one start is charged %d MiB, want 1784", got/mib)
	}
}

func TestACompleteReadingDuringRefillHoldsItsBaselineForTheNextWake(t *testing.T) {
	l := New(2048*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	l.Lend(m, 576*mib)
	l.Read(m, 450*mib, false, 0, at(20))
	l.Rest(waits, false, at(21))
	l.Read(m, 1400*mib, false, 0, at(22))
	l.Read(m, 600*mib, true, 0, at(23))
	l.Restored(m, at(23))
	l.Rest(waits, true, at(24))

	l.Lend(m, 576*mib)
	l.Read(m, 600*mib, true, 0, at(50))
	l.Rest(waits, false, at(51))
	if got := used(l, 51); got != (1400+576)*mib {
		t.Fatalf("at the next wake the VM is charged %d MiB, want 1976", got/mib)
	}
}

func TestARefillKeepsOnlyTheLoanShownByAWholeReading(t *testing.T) {
	for _, c := range []struct {
		name        string
		shown, read uint64
		during      uint64
	}{
		{"before inflation", 0, 1000, 0},
		{"partway through inflation", 64, 936, 0},
		{"whole reading during refill", 0, 1000, 1000},
		{"lower whole reading during refill", 0, 1000, 450},
	} {
		t.Run(c.name, func(t *testing.T) {
			l := New(2048*mib, false)
			m, waits := resting(t, l, "ath_a", 5, 1000*mib)
			l.Lend(m, 0)
			if c.shown > 0 {
				l.Lend(m, c.shown*mib)
			}
			l.Read(m, c.read*mib, false, 0, at(20))
			for cycle := range 3 {
				s := 21 + 60*float64(cycle)
				l.Lend(m, 576*mib)
				l.Read(m, 300*mib, true, 0, at(s))
				l.Rest(waits, false, at(s+1))
				if cycle == 0 && c.during > 0 {
					l.Read(m, c.during*mib, false, 0, at(s+2))
				}
				l.Restored(m, at(s+2))
				l.Read(m, 300*mib, true, 0, at(s+13))
				if got := used(l, s+13); got != 1000*mib {
					t.Fatalf("cycle %d: after the refill expires the VM is charged %d MiB, want 1000", cycle+1, got/mib)
				}
				l.Rest(waits, true, at(s+13))
			}
		})
	}
}

func TestAWholeSampleAcrossActiveWorkLowersTheCharge(t *testing.T) {
	l := New(1400*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	l.Rest(waits, false, at(20))
	sample := l.Sample(m)
	l.Stir(m, at(21))
	l.ReadSample(m, sample, 800*mib, false, 0, at(20.5))
	if got := used(l, 21); m.lesser || got != 800*mib {
		t.Fatalf("the sample left lesser %t and charged %d MiB, want a whole 800 MiB", m.lesser, got/mib)
	}
}

func TestASampleAcrossAWakeKeepsTheLoanInTheRefillFloor(t *testing.T) {
	l := New(1400*mib, false)
	m, _ := resting(t, l, "ath_a", 5, 1000*mib)
	l.Lend(m, 576*mib)
	sample := l.Sample(m)
	l.Stir(m, at(21))
	l.Restored(m, at(22))
	l.ReadSample(m, sample, 450*mib, false, 0, at(20))

	if !m.lesser || m.refillBase != 1000*mib || m.refillFloor != 1026*mib {
		t.Fatalf("the crossed sample left lesser %t, base %d MiB, floor %d MiB", m.lesser, m.refillBase/mib, m.refillFloor/mib)
	}
	if got := used(l, 32); got != 1026*mib {
		t.Fatalf("after refill expiry the VM is charged %d MiB, want 1026", got/mib)
	}
	if ev := l.Place(inVM(m, "p2"), at(32)); len(ev.Admitted)+len(ev.Refused) != 0 {
		t.Fatalf("the start should wait for room: %+v", ev)
	}
}

func TestASampleAcrossInflationDoesNotCreditTheNewLoan(t *testing.T) {
	l := New(1400*mib, false)
	m, _ := resting(t, l, "ath_a", 5, 900*mib)
	l.Lend(m, 0)
	sample := l.Sample(m)
	l.Lend(m, 64*mib)
	l.ReadSample(m, sample, 900*mib, false, 0, at(20))
	if !m.lesser || m.shown != 0 {
		t.Fatalf("the crossed sample left lesser %t and showed %d bytes lent", m.lesser, m.shown)
	}
	l.Stir(m, at(21))
	l.Restored(m, at(22))
	if got := used(l, 32); got != 900*mib {
		t.Fatalf("after refill expiry the VM is charged %d MiB, want 900", got/mib)
	}
}

func TestAWholeSampleAcrossInflationKeepsTheEarlierLoanCharged(t *testing.T) {
	for _, name := range []string{"unshown", "already shown"} {
		t.Run(name, func(t *testing.T) {
			l := New(1400*mib, false)
			m, _ := resting(t, l, "ath_a", 5, 1000*mib)
			l.Lend(m, 64*mib)
			if name == "already shown" {
				l.Read(m, 936*mib, false, 0, at(20))
			}
			sample := l.Sample(m)
			l.Lend(m, 128*mib)
			l.ReadSample(m, sample, 962*mib, false, 0, at(20.5))
			l.Stir(m, at(21))
			l.Restored(m, at(22))
			if got := used(l, 32); got != 1026*mib {
				t.Fatalf("after refill expiry the VM is charged %d MiB, want 1026", got/mib)
			}
			if ev := l.Place(inVM(m, "p2"), at(32)); len(ev.Admitted)+len(ev.Refused) != 0 {
				t.Fatalf("the start should wait for room: %+v", ev)
			}
		})
	}
}

func TestAPartialSampleAcrossAWakeDoesNotAddTheLoan(t *testing.T) {
	l := New(1400*mib, false)
	m, _ := resting(t, l, "ath_a", 5, 1000*mib)
	l.Lend(m, 576*mib)
	sample := l.Sample(m)
	l.Stir(m, at(21))
	l.Restored(m, at(22))
	l.ReadSample(m, sample, 700*mib, true, 0, at(20))
	l.Read(m, 700*mib, true, 0, at(32))
	if got := used(l, 32); got != 1000*mib {
		t.Fatalf("after refill expiry the VM is charged %d MiB, want 1000", got/mib)
	}
}

func TestWholeSamplesDuringRestorationDoNotCountTheLoan(t *testing.T) {
	l := New(1400*mib, false)
	m, _ := resting(t, l, "ath_a", 5, 1000*mib)
	l.Lend(m, 576*mib)
	l.Stir(m, at(21))
	l.Read(m, 1000*mib, false, 0, at(22))
	if m.shown != 0 {
		t.Errorf("the reading during restoration showed %d MiB lent, want 0", m.shown/mib)
	}
	sample := l.Sample(m)
	l.Restored(m, at(23))
	l.ReadSample(m, sample, 1000*mib, false, 0, at(22.5))
	if got := used(l, 32); got != 1000*mib {
		t.Fatalf("after refill expiry the VM is charged %d MiB, want 1000", got/mib)
	}
}

// Where the kernel gives lesser readings alone, a VM that gives memory back and
// takes it again is held above the same each time, and once that is no longer
// reserved it is charged what it was measured to hold, not what was reserved
// beside: however often it is woken, it takes no room it does not hold.
func TestWakesUnderLesserReadingsDoNotAddUp(t *testing.T) {
	l := New(2048*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	is := func(cycle int, when string, s float64, want uint64) {
		t.Helper()
		if got := used(l, s); got != want {
			t.Fatalf("cycle %d, %s: the VM is charged %d MiB, want %d", cycle, when, got/mib, want/mib)
		}
	}
	for cycle := range 4 {
		s := 20 + 60*float64(cycle)
		l.Lend(m, 0)
		l.Lend(m, 576*mib)
		l.Read(m, 300*mib, true, 0, at(s))
		is(cycle, "its memory given back", s, 1000*mib)
		l.Rest(waits, false, at(s+1))
		is(cycle, "woken", s+1, 1576*mib)
		l.Read(m, 700*mib, true, 0, at(s+2))
		l.Restored(m, at(s+2))
		is(cycle, "made whole", s+2, 1576*mib)
		l.Read(m, 700*mib, true, 0, at(s+13))
		is(cycle, "that no longer reserved", s+13, 1000*mib)
		is(cycle, "its reading old", s+20, 1000*mib)
		l.Rest(waits, true, at(s+20))
	}
	other := session("ath_b", "q1")
	admitted(t, l.Place(other, at(300)), other)
}

// What a whole reading showed gone, and the VM took again, is held once it is no
// longer reserved until a whole reading says otherwise: a lesser one does not
// say that it is not there. That adds up no more than the other does.
func TestWhatIsTakenAgainIsHeldUntilAWholeReading(t *testing.T) {
	l := New(4096*mib, false)
	m, waits := resting(t, l, "ath_a", 5, 1000*mib)
	for cycle := range 3 {
		s := 20 + 60*float64(cycle)
		l.Lend(m, 0)
		l.Lend(m, 576*mib)
		l.Read(m, 450*mib, false, 0, at(s))
		l.Rest(waits, false, at(s+1))
		l.Restored(m, at(s+1))
		for _, after := range []float64{2, 13, 30} {
			l.Read(m, 200*mib, true, 0, at(s+after))
			if got := used(l, s+after); got != 1026*mib {
				t.Fatalf("cycle %d, %.0f s after its wake: read lesser, the VM is charged %d MiB, want what it was read at and took again, 1026", cycle, after-1, got/mib)
			}
		}
		l.Read(m, 600*mib, false, 0, at(s+31))
		if got := used(l, s+31); got != 600*mib {
			t.Fatalf("cycle %d: read whole at 600 MiB the VM is charged %d", cycle, got/mib)
		}
		l.Rest(waits, true, at(s+31))
	}
}
