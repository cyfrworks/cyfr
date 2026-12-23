// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package admission

import (
	"slices"
	"testing"
	"time"
)

// A session whose program waits for its next work is work at rest: it gives
// way as a kept runner and a VM with nothing at work in it do.

// waiting is a session of m's, or of the host's for nil, read at bytes, whose
// program waits since s seconds.
func waiting(t *testing.T, l *Ledger, m *Entry, athanor, subject string, s float64, bytes uint64) *Entry {
	t.Helper()
	e := session(athanor, subject)
	e.Machine = m
	spawned(t, l, e, 0, bytes)
	l.Rest(e, true, at(s))
	return e
}

// busy is athanor's VM read at bytes at 20 s, one program at work in it and
// one, answered, that has waited since s seconds and holds 500 MiB.
func busy(t *testing.T, l *Ledger, athanor string, s float64, bytes uint64) (m, waits *Entry) {
	t.Helper()
	m = NewMachine("backends", athanor, "vm-"+athanor)
	spawned(t, l, inVM(m, "p1"), 0, 100*mib)
	l.Spawned(m, at(0))
	waits = waiting(t, l, m, athanor, "p2", s, 500*mib)
	l.Read(m, bytes, false, 0, at(20))
	l.Read(waits, 500*mib, false, 0, at(20))
	return m, waits
}

func gaveWay(t *testing.T, ev Events, want ...*Entry) {
	t.Helper()
	if !slices.Equal(ev.GiveWay, want) {
		t.Fatalf("asked %v to give way, want %v", ev.GiveWay, want)
	}
}

// The program that waits longest goes first, no more of them than the start
// needs, and the start is admitted once it has gone. One at work is asked for
// nothing, however full the machine.
func TestTheProgramThatWaitsLongestGivesWayToAStart(t *testing.T) {
	l := New(1500*mib, false)
	works := session("ath_a", "p1")
	spawned(t, l, works, 0, 380*mib)
	late := waiting(t, l, nil, "ath_a", "p2", 6, 380*mib)
	early := waiting(t, l, nil, "ath_b", "p3", 5, 380*mib)
	for _, e := range []*Entry{works, late, early} {
		l.Read(e, 380*mib, false, 0, at(20))
	}
	start := session("ath_c", "p4")
	ev := l.Place(start, at(20))
	gaveWay(t, ev, early)
	l.Ending(early, at(20))
	// While it leaves, the next second asks no other in its place.
	gaveWay(t, l.Tick(at(21)))
	admitted(t, l.Drop(early, at(21.5)), start)
}

// A program given work as it was asked is asked for nothing: the next that
// waits is asked in its place.
func TestAProgramAtWorkAgainIsAskedForNothing(t *testing.T) {
	l := New(1500*mib, false)
	first := waiting(t, l, nil, "ath_a", "p1", 5, 700*mib)
	second := waiting(t, l, nil, "ath_b", "p2", 6, 700*mib)
	l.Read(first, 700*mib, false, 0, at(20))
	l.Read(second, 700*mib, false, 0, at(20))
	gaveWay(t, l.Place(session("ath_c", "p3"), at(20)), first)
	gaveWay(t, l.Rest(first, false, at(20)), second)
	gaveWay(t, l.Tick(at(21)), second)
}

// A program that begins to wait as a start waits for room is asked at once.
func TestAProgramThatBeginsToWaitIsAskedForAStartThatWaits(t *testing.T) {
	l := New(1000*mib, false)
	e := session("ath_a", "p1")
	spawned(t, l, e, 0, 900*mib)
	l.Read(e, 900*mib, false, 0, at(20))
	gaveWay(t, l.Place(session("ath_b", "p2"), at(20)))
	gaveWay(t, l.Rest(e, true, at(21)), e)
}

// A person at their own ceiling has their own waiting programs end for their
// next start, longest waiting first, and no one else's.
func TestAPersonsOwnWaitingProgramsMakeRoomUnderTheirCeiling(t *testing.T) {
	l := New(8192*mib, false)
	other := waiting(t, l, nil, "ath_b", "p9", 1, 400*mib)
	late := waiting(t, l, nil, "ath_a", "p2", 6, 400*mib)
	early := waiting(t, l, nil, "ath_a", "p1", 5, 400*mib)
	for _, e := range []*Entry{other, late, early} {
		l.Read(e, 400*mib, false, 0, at(20))
	}
	start := session("ath_a", "p3")
	start.AthanorMax = 1000 * mib
	gaveWay(t, l.Place(start, at(20)), early)
	l.Ending(early, at(20))
	gaveWay(t, l.Tick(at(21)))
	admitted(t, l.Drop(early, at(21.5)), start)
}

// A person's VM whose programs all wait is at rest since the last answer. It
// is one piece of work: its programs are asked first, and the VM itself once
// they have gone.
func TestAVMWhoseProgramsAllWaitIsAtRestSinceTheLastAnswer(t *testing.T) {
	l := New(2048*mib, false)
	m := NewMachine("backends", "ath_a", "vm-a")
	first := waiting(t, l, m, "ath_a", "p1", 5, 100*mib)
	second := inVM(m, "p2")
	spawned(t, l, second, 0, 100*mib)
	l.Spawned(m, at(0))
	l.Read(m, 1500*mib, false, 0, at(20))
	if l.Rests(m) {
		t.Fatal("a VM with a program at work is at rest")
	}
	l.Rest(second, true, at(30))
	if got := l.RestsFor(m, at(90)); got != time.Minute {
		t.Fatalf("the VM has been at rest for %s a minute after its last answer", got)
	}
	l.Read(m, 1500*mib, false, 0, at(90))
	start := inVM(NewMachine("backends", "ath_b", "vm-b"), "q1")
	gaveWay(t, l.Place(start, at(90)), first, second)
	l.Ending(first, at(90))
	l.Ending(second, at(90))
	gaveWay(t, l.Drop(first, at(90.5)))
	gaveWay(t, l.Drop(second, at(90.5)), m)
	if got := l.RestsFor(m, at(90.5)); got != 60500*time.Millisecond {
		t.Fatalf("once its programs left, the VM has been at rest for %s, want since its last answer", got)
	}
	l.Ending(m, at(91))
	admitted(t, l.Drop(m, at(92)), start)
}

// A program that waits beside one at work in its person's VM gives way too:
// its VM stays, and the start is admitted once the VM's reading shows the
// room. Until it does no other program is asked in its place.
func TestAProgramThatWaitsInABusyVMGivesWay(t *testing.T) {
	l := New(4096*mib, false)
	m, waits := busy(t, l, "ath_a", 5, 2000*mib)
	busy(t, l, "ath_b", 6, 1900*mib)
	start := session("ath_c", "p4")
	gaveWay(t, l.Place(start, at(20)), waits)
	l.Ending(waits, at(20))
	gaveWay(t, l.Drop(waits, at(20.5)))
	gaveWay(t, l.Tick(at(21)))
	l.Read(m, 1500*mib, false, 0, at(21.5))
	admitted(t, l.Tick(at(22)), start)
}

// A VM's ask for memory waits while a program that waited leaves for it,
// until what it held shows as free, and is granted then.
func TestAnAskForMemoryWaitsForAProgramThatWaited(t *testing.T) {
	l := New(4096*mib, false)
	m, _ := busy(t, l, "ath_a", 6, 2000*mib)
	other, waits := busy(t, l, "ath_b", 5, 1900*mib)
	// All there is first, so the next ask finds none.
	l.Grow(m, 2400*mib, at(20))
	l.Read(m, 2000*mib, false, 0, at(31))
	l.Read(other, 1900*mib, false, 0, at(31))
	ev := l.Grow(m, 2400*mib, at(31))
	gaveWay(t, ev, waits)
	l.Ending(waits, at(31))
	for _, ev := range []Events{ev, l.Tick(at(32)), l.Drop(waits, at(32.5)), l.Tick(at(33))} {
		if len(ev.Settled) != 0 {
			t.Fatalf("the ask was settled at %d MiB while a program was leaving for it", m.Room()/mib)
		}
	}
	l.Read(other, 1400*mib, false, 0, at(33.5))
	if ev := l.Tick(at(34)); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != 2400*mib {
		t.Fatalf("once the room is there: %+v, may hold %d MiB", ev, m.Room()/mib)
	}
}

// One that cannot end holds no start up for its whole wait: past GiveWayFor
// the next that waits is asked, and only what has gone is room for the start.
// So it is on the host and where each person's programs are in a VM of theirs.
func TestAProgramThatDoesNotEndIsNotWaitedForForever(t *testing.T) {
	for _, vms := range []bool{false, true} {
		l := New(1500*mib, false)
		place := func(athanor, subject string, s float64) (holds, waits *Entry) {
			if !vms {
				e := waiting(t, l, nil, athanor, subject, s, 700*mib)
				return e, e
			}
			m := NewMachine("backends", athanor, "vm-"+athanor)
			e := waiting(t, l, m, athanor, subject, s, 100*mib)
			l.Spawned(m, at(0))
			return m, e
		}
		holdsStuck, stuck := place("ath_a", "p1", 5)
		holdsNext, next := place("ath_b", "p2", 6)
		read := func(s float64) {
			l.Read(holdsStuck, 700*mib, false, 0, at(s))
			l.Read(holdsNext, 700*mib, false, 0, at(s))
		}
		read(20)
		start := session("ath_c", "p3")
		gaveWay(t, l.Place(start, at(20)), stuck)
		l.Ending(stuck, at(20))
		read(29)
		gaveWay(t, l.Tick(at(29)))
		read(20 + GiveWayFor.Seconds())
		ev := l.Tick(at(20 + GiveWayFor.Seconds()))
		gaveWay(t, ev, next)
		admitted(t, ev)
		l.Ending(next, at(31))
		ev = l.Drop(next, at(32))
		if vms {
			admitted(t, ev)
			gaveWay(t, ev, holdsNext)
			l.Ending(holdsNext, at(32))
			ev = l.Drop(holdsNext, at(33))
		}
		admitted(t, ev, start)
	}
}

// A machine nearly full asks no program that waits to go while no one needs
// its place, though it asks a VM with none in it.
func TestAProgramThatWaitsDoesNotGiveWayToRoomToSpare(t *testing.T) {
	l := New(2048*mib, false)
	m := NewMachine("backends", "ath_a", "vm-a")
	waits := waiting(t, l, m, "ath_a", "p1", 5, 100*mib)
	l.Spawned(m, at(0))
	empty := NewMachine("backends", "ath_b", "vm-b")
	last := inVM(empty, "p2")
	spawned(t, l, last, 0, 100*mib)
	l.Spawned(empty, at(0))
	l.Read(m, 900*mib, false, 0, at(20))
	l.Read(empty, 900*mib, false, 0, at(20))
	l.Drop(last, at(20))
	gaveWay(t, l.Tick(at(21)), empty)
	l.Ending(empty, at(21))
	l.Drop(empty, at(22))
	l.Read(m, 1800*mib, false, 0, at(23))
	gaveWay(t, l.Tick(at(23)))
	gaveWay(t, l.Place(session("ath_c", "p3"), at(23)), waits)
}
