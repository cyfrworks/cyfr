// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package admission

import (
	"cmp"
	"maps"
	"slices"
	"testing"
	"time"
)

// inVM is a session of athanor's placed in its VM m.
func inVM(m *Entry, subject string) *Entry {
	e := session(m.Athanor, subject)
	e.Machine = m
	return e
}

func used(l *Ledger, s float64) uint64 { return l.used(l.inFloor(), at(s)) }

// A person's first session boots their VM: its start reserves its own
// allowance and the VM's beside it, and from the VMM's start the host is
// charged the VM's reading, never under what its starts hold, and never
// the session's own reading on top of it.
func TestAFirstSessionInAVMReservesItsAllowanceAndTheVMsOwn(t *testing.T) {
	work := uint64(4096 * mib)
	l := New(work, false)
	m := NewMachine("backends", "ath_a", nil)
	a := inVM(m, "p1")
	if ev := l.Place(a, at(0)); !slices.Equal(ev.Admitted, []*Entry{a}) {
		t.Fatalf("admitted %v, want the session alone: a VM is never answered placed", ev.Admitted)
	}
	if !m.Admitted() {
		t.Fatal("the VM was not admitted with its first session")
	}
	if got, want := used(l, 0), 384*mib+MachineBytes; got != want {
		t.Fatalf("a booting VM's first start holds %d, want %d", got, want)
	}
	// The VMM starts at 1 s and reads 200 MiB; the session spawns at 2 s
	// and its guest reading is 90 MiB, which is under the VM's and never
	// added to it.
	l.Spawned(m, at(1))
	l.Read(m, 200*mib, false, 0, at(1))
	l.Spawned(a, at(2))
	l.Read(a, 90*mib, false, 0, at(2))
	if got, want := used(l, 5), 384*mib+MachineBytes; got != want {
		t.Fatalf("during both allowances' time the VM holds %d, want %d", got, want)
	}
	// Past the VM's own allowance (11 s) only the session's is held.
	l.Read(m, 300*mib, false, 0, at(11.5))
	if got, want := used(l, 11.5), uint64(384*mib); got != want {
		t.Fatalf("past the VM's own allowance it holds %d, want the session's %d", got, want)
	}
	// Past the session's (12 s): the VM's reading alone.
	l.Read(m, 450*mib, false, 0, at(12.5))
	if got, want := used(l, 12.5), uint64(450*mib); got != want {
		t.Fatalf("past every allowance the host is charged %d, want the VM's reading %d", got, want)
	}
	if got := l.charge(a, at(12.5)); got != 0 {
		t.Fatalf("a session in a VM is charged %d of its own", got)
	}
	// The person's counters are the session's guest reading and the VM's
	// own, its charge less that reading: together the VM's charge.
	if r := l.Report("backends", 0, nil, at(12.5)); r.Used != 450*mib {
		t.Fatalf("the report's used %d, want the VM's reading", r.Used)
	} else {
		got := map[string]uint64{}
		for _, c := range r.Counters {
			got[c.Kind+":"+c.Subject] += c.Bytes
		}
		if want := map[string]uint64{"program:p1": 90 * mib, ComputerKind + ":": 360 * mib}; !maps.Equal(got, want) {
			t.Fatalf("the counters hold %v, want the session's guest reading and the VM's own, %v", got, want)
		}
	}
}

// A second session joins the running VM: its start holds the VM's reading
// at its admission and its allowance, never the VM's own again.
func TestASecondSessionJoinsItsVMsCharge(t *testing.T) {
	l := New(4096*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	a := inVM(m, "p1")
	spawned(t, l, a, 0, 80*mib)
	l.Spawned(m, at(0))
	l.Read(m, 500*mib, false, 0, at(20))
	b := inVM(m, "p2")
	if got := b.startNeed(); got != 384*mib {
		t.Fatalf("a start in a running VM needs %d, want a session's allowance alone", got)
	}
	admitted(t, l.Place(b, at(20)), b)
	if got, want := used(l, 21), uint64((500+384)*mib); got != want {
		t.Fatalf("the VM with a session starting holds %d, want its reading at the admission and the allowance %d", got, want)
	}
	l.Spawned(b, at(21))
	l.Read(m, 620*mib, false, 0, at(32))
	if got, want := used(l, 32), uint64(620*mib); got != want {
		t.Fatalf("once the start's time passed the VM holds %d, want its reading %d", got, want)
	}
}

// The VM's charge counts toward its person's ceiling: a person at their
// ceiling is refused a start in their VM as they would be on the host.
func TestAPersonAtTheirCeilingIsRefusedAStartInTheirVM(t *testing.T) {
	l := New(8192*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	a := inVM(m, "p1")
	a.AthanorMax = 1200 * mib
	spawned(t, l, a, 0, 100*mib)
	l.Spawned(m, at(0))
	l.Read(m, 900*mib, false, 0, at(15))
	b := inVM(m, "p2")
	b.AthanorMax = 1200 * mib
	if ev := l.Place(b, at(15)); len(ev.Admitted) != 0 || len(ev.Refused) != 0 {
		t.Fatalf("a start over its person's ceiling was settled at once: %+v", ev)
	}
	ev := l.Tick(at(15 + RoomWait.Seconds()))
	if len(ev.Refused) != 1 || ev.Refused[0].Entry != b {
		t.Fatalf("a start held by its person's ceiling was not refused at its wait's end: %+v", ev)
	}
	// On the host the same person with the same charge is refused alike.
	h := New(8192*mib, false)
	ha := session("ath_a", "p1")
	ha.AthanorMax = 1200 * mib
	spawned(t, h, ha, 0, 900*mib)
	hb := session("ath_a", "p2")
	hb.AthanorMax = 1200 * mib
	h.Place(hb, at(15))
	if ev := h.Tick(at(15 + RoomWait.Seconds())); len(ev.Refused) != 1 {
		t.Fatalf("on the host the start is not refused alike: %+v", ev)
	}
}

// A VM that holds no session is idle work: at a full pool it is asked to
// give way, beside kept runners, oldest at rest first, before any start is
// refused; a VM that holds a session, or one a waiting start needs, is not.
func TestAnIdleVMGivesWayToAStartAtAFullPool(t *testing.T) {
	l := New(2048*mib, false)
	m := NewMachine("backends", "ath_a", "vm-a")
	a := inVM(m, "p1")
	spawned(t, l, a, 0, 100*mib)
	l.Spawned(m, at(0))
	l.Read(m, 1700*mib, false, 0, at(20))
	// While its session lives it is not asked.
	other := session("ath_b", "q1")
	if ev := l.Place(other, at(20)); len(ev.GiveWay) != 0 || len(ev.Admitted) != 0 {
		t.Fatalf("a VM with a session was asked to give way, or the start fit: %+v", ev)
	}
	l.Drop(other, at(20))
	l.Drop(a, at(21))
	if l.Sessions(m) != 0 {
		t.Fatal("the VM still holds a session")
	}
	// A start of its own person needs it: it is not asked.
	own := inVM(m, "p2")
	if ev := l.Place(own, at(22)); len(ev.GiveWay) != 0 {
		t.Fatalf("the VM a waiting start needs was asked to give way: %+v", ev)
	}
	l.Drop(own, at(22))
	// Another person's start: the idle VM is asked, and once it is gone
	// the start is admitted.
	b := session("ath_b", "q2")
	ev := l.Place(b, at(23))
	if !slices.Equal(ev.GiveWay, []*Entry{m}) {
		t.Fatalf("asked %v to give way, want the idle VM", ev.GiveWay)
	}
	l.Ending(m, at(24))
	admitted(t, l.Drop(m, at(25)), b)
	if got, want := free(l, 25), uint64((2048-384)*mib); got != want {
		t.Fatalf("after the VM's release %d is free, want %d", got, want)
	}
}

// A refusal's account holds a person's VM beside their sessions: each
// session's holding is its reading, the VM's own is its charge less them,
// and the person's holdings together are the VM's charge, none of it
// another's.
func TestARefusalCountsAPersonsVMAsTheirsBesideTheirSessions(t *testing.T) {
	l := New(2048*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	a, b := inVM(m, "p1"), inVM(m, "p2")
	spawned(t, l, a, 0, 100*mib)
	spawned(t, l, b, 0, 50*mib)
	l.Spawned(m, at(0))
	l.Read(m, 1700*mib, false, 0, at(20))
	c := inVM(m, "p3")
	l.Place(c, at(20))
	ev := l.Tick(at(20 + RoomWait.Seconds()))
	if len(ev.Refused) != 1 {
		t.Fatalf("the start was not refused: %+v", ev)
	}
	h := ev.Refused[0].Held
	var mine uint64
	for _, k := range h.Mine {
		mine += k.Bytes
	}
	if mine != 1700*mib || h.Others != 0 {
		t.Fatalf("the person holds %d and others %d, want the VM's charge %d as theirs: %+v", mine, h.Others, 1700*mib, h.Mine)
	}
	want := []Holding{{Kind: "program", Subject: "p1", Bytes: 100 * mib}, {Kind: "program", Subject: "p2", Bytes: 50 * mib},
		{Kind: ComputerKind, Bytes: 1550 * mib}}
	slices.SortFunc(h.Mine, func(a, b Holding) int { return cmp.Compare(a.Kind+a.Subject, b.Kind+b.Subject) })
	slices.SortFunc(want, func(a, b Holding) int { return cmp.Compare(a.Kind+a.Subject, b.Kind+b.Subject) })
	if !slices.Equal(h.Mine, want) {
		t.Fatalf("the person's holdings %+v, want each session's reading and the VM's own %+v", h.Mine, want)
	}
}

// The start that boots a person's VM needs room for its allowance and the
// VM's own together: in a pool that holds one but not both it waits, and
// is refused at once where no pool of W could hold both; a start in a VM
// already admitted needs its allowance alone.
func TestABootingStartNeedsTheVMsOwnRoomBesideItsAllowance(t *testing.T) {
	small := New(600*mib, false)
	if ev := small.Place(inVM(NewMachine("backends", "ath_a", nil), "p1"), at(0)); len(ev.Refused) != 1 {
		t.Fatalf("a booting start no pool of 600 MiB holds was not refused at once: %+v", ev)
	}
	l := New(1150*mib, false)
	held := session("ath_b", "q1")
	spawned(t, l, held, 0, 500*mib)
	l.Read(held, 500*mib, false, 0, at(20))
	m := NewMachine("backends", "ath_a", nil)
	boot := inVM(m, "p1")
	if ev := l.Place(boot, at(20)); len(ev.Admitted) != 0 {
		t.Fatalf("a booting start was admitted with %d free beside its %d: %+v", free(l, 20), boot.startNeed(), ev)
	}
	l.Drop(boot, at(21))
	l.Drop(held, at(21))
	first := inVM(m, "p1")
	admitted(t, l.Place(first, at(22)), first)
	// 396 MiB are left: a session joining the admitted VM fits, another
	// person's booting start does not.
	join := inVM(m, "p2")
	admitted(t, l.Place(join, at(22)), join)
	other := inVM(NewMachine("backends", "ath_c", nil), "r1")
	if ev := l.Place(other, at(22)); len(ev.Admitted) != 0 {
		t.Fatalf("another person's booting start was admitted: %+v", ev)
	}
	if got, want := inVM(NewMachine("backends", "ath_d", nil), "s1").startNeed(), uint64((384+340)*mib); got != want {
		t.Fatalf("a booting start needs %d, want %d", got, want)
	}
}

// A VM placed alone, booted for a folder's reset or retirement, needs its
// own allowance alone: it is refused at once where no pool of W holds it,
// waits where W is full, and once admitted its sessions join it on their
// allowances alone. Its charge counts toward its person's ceiling as any
// VM's does.
func TestAVMPlacedAloneNeedsItsOwnAndCountsToItsPersonsCeiling(t *testing.T) {
	own := MachineBytes
	if ev := New(own-mib, false).Place(NewMachine("backends", "ath_a", nil), at(0)); len(ev.Refused) != 1 {
		t.Fatalf("a VM no pool of W holds was not refused at once: %+v", ev)
	}
	l := New(own+383*mib, false)
	held := session("ath_b", "q1")
	spawned(t, l, held, 0, 384*mib)
	m := NewMachine("backends", "ath_a", nil)
	if ev := l.Place(m, at(1)); len(ev.Admitted) != 0 {
		t.Fatalf("a VM was admitted with %d free beside its own %d: %+v", free(l, 1), own, ev)
	}
	l.Drop(held, at(2))
	if !m.Admitted() {
		t.Fatal("a VM placed alone was not admitted once its room came")
	}
	if got := used(l, 2); got != own {
		t.Fatalf("the pool holds %d with the VM alone, want its own %d", got, own)
	}
	join := inVM(m, "p1")
	if got := join.startNeed(); got != 384*mib {
		t.Fatalf("a session joining the VM needs %d, want its allowance alone", got)
	}
	// Its person's ceiling: a session of theirs on the host that would fit
	// beside nothing is refused beside the VM.
	l2 := New(8192*mib, false)
	m2 := NewMachine("backends", "ath_c", nil)
	admitted(t, l2.Place(m2, at(0)), m2)
	capped := session("ath_c", "r1")
	capped.AthanorMax = own + 100*mib
	if ev := l2.Place(capped, at(0)); len(ev.Admitted) != 0 {
		t.Fatalf("a session past its person's ceiling beside their VM was admitted: %+v", ev)
	}
}

// Each start under way in a VM holds its allowance above the VM's reading
// at its own admission (@Fable3's, 4742 fail 3): a later start admitted
// while an earlier one's allowance time runs, the earlier grown past its
// own, holds its 384 MiB above what the VM read then.
func TestALaterStartHoldsTheReadingAtItsOwnAdmission(t *testing.T) {
	l := New(8192*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	z := inVM(m, "p0")
	spawned(t, l, z, 0, 50*mib)
	l.Spawned(m, at(0))
	l.Read(m, 450*mib, false, 0, at(20))
	l.Drop(z, at(20))
	a := inVM(m, "p1")
	admitted(t, l.Place(a, at(30)), a)
	l.Spawned(a, at(30))
	l.Read(m, 1450*mib, false, 0, at(35))
	l.Read(a, 1000*mib, false, 0, at(35))
	b := inVM(m, "p2")
	admitted(t, l.Place(b, at(35)), b)
	if got, want := used(l, 35.5), uint64((1450+384)*mib); got < want {
		t.Fatalf("B's start holds %d MiB over the VM's reading at its admission, want its allowance, 384 (used %d MiB, want at least %d)",
			(got-1450*mib)/mib, got/mib, want/mib)
	}
}

// The same two starts on the host hold A's reading and B's allowance: in
// the VM they hold that beside the VM's own reading at rest.
func TestTheSameStartsOnTheHostHoldAsInTheVM(t *testing.T) {
	l := New(8192*mib, false)
	a := session("ath_a", "p1")
	admitted(t, l.Place(a, at(30)), a)
	l.Spawned(a, at(30))
	l.Read(a, 1000*mib, false, 0, at(35))
	b := session("ath_a", "p2")
	admitted(t, l.Place(b, at(35)), b)
	if got, want := used(l, 35.5), uint64((1000+384)*mib); got != want {
		t.Fatalf("on the host the two hold %d MiB, want %d", got/mib, want/mib)
	}
}

// At a full pool another person's start is not admitted into the room a
// later start in a VM holds (@Fable3's, 4742 fail 3).
func TestAnotherPersonIsNotAdmittedIntoALaterStartsRoom(t *testing.T) {
	l := New((1450+384+300)*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	z := inVM(m, "p0")
	spawned(t, l, z, 0, 50*mib)
	l.Spawned(m, at(0))
	l.Read(m, 450*mib, false, 0, at(20))
	l.Drop(z, at(20))
	a := inVM(m, "p1")
	admitted(t, l.Place(a, at(30)), a)
	l.Spawned(a, at(30))
	l.Read(m, 1450*mib, false, 0, at(35))
	l.Read(a, 1000*mib, false, 0, at(35))
	b := inVM(m, "p2")
	admitted(t, l.Place(b, at(35)), b)
	c := session("ath_c", "p3")
	if ev := l.Place(c, at(35.2)); len(ev.Admitted) != 0 {
		t.Fatalf("another person's start was admitted into the room of a start still under way: free was %d MiB before it", free(l, 35.1)/mib)
	}
}

// A VM's reading that is lesser, or stale, never takes its charge under the
// last one (R8 of 4742 fail 5): a VM read at 1,000 MiB and then at 200 MiB,
// lesser, is charged 1,000.
func TestAVMsLesserReadingStaysAtItsLastCharge(t *testing.T) {
	l := New(8192*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	a := inVM(m, "p1")
	spawned(t, l, a, 0, 50*mib)
	l.Spawned(m, at(0))
	l.Read(m, 1000*mib, false, 0, at(20))
	l.Read(m, 200*mib, true, 0, at(21))
	if got := l.charge(m, at(21)); got != 1000*mib {
		t.Fatalf("a VM read lesser is charged %d MiB, want its last charge, 1000", got/mib)
	}
	if got := l.charge(m, at(30)); got != 1000*mib {
		t.Fatalf("a VM whose reading is stale is charged %d MiB, want its last charge, 1000", got/mib)
	}
}

// A refusal counts the person's own VM at rest, which holds no session, as
// theirs, as their computer, not under others: a start of theirs refused
// at their ceiling is told their VM holds what it holds.
func TestARefusalCountsThePersonsVMAtRestAsTheirs(t *testing.T) {
	l := New(8192*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	z := inVM(m, "p0")
	spawned(t, l, z, 0, 50*mib)
	l.Spawned(m, at(0))
	l.Read(m, 600*mib, false, 0, at(20))
	l.Drop(z, at(20))
	b := inVM(m, "p1")
	b.AthanorMax = 800 * mib
	if ev := l.Place(b, at(21)); len(ev.Admitted) != 0 {
		t.Fatalf("a start past its person's ceiling was admitted: %+v", ev)
	}
	ev := l.Tick(at(21).Add(RoomWait + time.Second))
	if len(ev.Refused) != 1 {
		t.Fatalf("the start past its ceiling was not refused: %+v", ev)
	}
	h := ev.Refused[0].Held
	if len(h.Mine) != 1 || h.Mine[0].Bytes != 600*mib || h.Mine[0].Kind != ComputerKind || h.Others != 0 {
		t.Fatalf("the refusal holds %+v and others %d MiB, want the person's VM at rest, 600 MiB, as theirs", h.Mine, h.Others/mib)
	}
}

// A VM placed alone for a folder's operation, before any session of its,
// is named in a refusal as the person's computer, a kind a refusal's
// holdings may carry (Prima.LocusPool.read_held refuses any other).
func TestARefusalNamesAVMPlacedAloneAsTheirComputer(t *testing.T) {
	l := New(8192*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	admitted(t, l.Place(m, at(0)), m)
	b := inVM(m, "p1")
	b.AthanorMax = MachineBytes
	ev := l.Place(b, at(1))
	if len(ev.Admitted) != 0 {
		t.Fatalf("a start past its person's ceiling was admitted: %+v", ev)
	}
	if len(ev.Refused) == 0 {
		ev = l.Tick(at(1).Add(RoomWait + time.Second))
	}
	if len(ev.Refused) != 1 {
		t.Fatalf("the start past its ceiling was not refused: %+v", ev)
	}
	if h := ev.Refused[0].Held; len(h.Mine) != 1 || h.Mine[0].Kind != ComputerKind {
		t.Fatalf("the refusal holds %+v, want the person's VM placed alone as their computer", h.Mine)
	}
}

// Two starts under way in a running VM, the first not yet grown, each hold
// their allowance above the VM's reading, the later one's and the earlier
// one's together (5499's second note): the VM at rest reads 450 MiB, and
// with two starts admitted it holds 450 and 384 twice, as the same two
// starts on the host hold 384 twice.
func TestTwoStartsInARunningVMHoldBothAllowances(t *testing.T) {
	l := New(8192*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	z := inVM(m, "p0")
	spawned(t, l, z, 0, 50*mib)
	l.Spawned(m, at(0))
	l.Read(m, 450*mib, false, 0, at(20))
	l.Drop(z, at(20))
	a := inVM(m, "p1")
	admitted(t, l.Place(a, at(30)), a)
	l.Spawned(a, at(30))
	b := inVM(m, "p2")
	admitted(t, l.Place(b, at(31)), b)
	if got, want := used(l, 31.5), uint64((450+384+384)*mib); got != want {
		t.Fatalf("two starts under way in a VM at rest hold %d MiB, want the VM's reading and both allowances, %d", got/mib, want/mib)
	}
}

// A VM a folder's operation holds is not at rest: a start that needs room
// asks the other VM at rest, though the held one has rested longer. Let go,
// it is at rest from then, so the VM that has rested longer is asked first.
func TestAHeldVMIsNotAtRestAndRestsFromItsLetGo(t *testing.T) {
	l := New(4096*mib, false)
	a := NewMachine("backends", "ath_a", "vm-a")
	b := NewMachine("backends", "ath_b", "vm-b")
	for i, m := range []*Entry{a, b} {
		s := inVM(m, "p1")
		spawned(t, l, s, float64(i), 100*mib)
		l.Spawned(m, at(float64(i)))
		l.Read(m, 1900*mib, false, 0, at(20))
		l.Drop(s, at(21+float64(i)))
	}
	if !l.Rests(a) || !l.Rests(b) {
		t.Fatalf("two VMs whose sessions left: a at rest %t, b %t", l.Rests(a), l.Rests(b))
	}
	l.Hold(a, at(22.5))
	if l.Rests(a) {
		t.Fatal("a VM a folder's operation holds is at rest")
	}
	c := session("ath_c", "q1")
	if ev := l.Place(c, at(23)); !slices.Equal(ev.GiveWay, []*Entry{b}) {
		t.Fatalf("asked %v to give way while a was held, want b alone", ev.GiveWay)
	}
	l.Drop(c, at(23))
	l.LetGo(a, at(24))
	if !l.Rests(a) {
		t.Fatal("a VM let go with no session is not at rest")
	}
	// A second with less than a program's allowance free asks the VM at
	// rest longest: b, at rest since 22, before a, at rest since 24.
	if ev := l.Tick(at(25)); !slices.Equal(ev.GiveWay, []*Entry{b}) {
		t.Fatalf("asked %v to give way, want b, at rest longer than a let go at 24", ev.GiveWay)
	}
}

// The ledger of a person's VM beside the warm floor (the image suite's
// ledger cases run with no floor kept): the runtime's fresh runner keeps F,
// and the person's VM, whose guest is the work pool less F as the keeper
// sizes it, is charged in what W leaves beside F. At every step the
// report's floor is F, its used the sum of every charge outside the floor,
// and what is free W less both. A first session boots the VM with its
// reservation; a second joins and adds nothing but its start; at a full
// pool another person's start is refused while the first person's sessions
// live, and once they have ended their idle VM gives way to it; with every
// VM released, free is what it was before the first boot.
func TestTheLedgerOfAPersonsVMBesideTheFloor(t *testing.T) {
	work := uint64(1536 * mib)
	first := Allowance(Session) + MachineBytes
	l := New(work, true)
	floor := runner("runtime")
	spawned(t, l, floor, 0, 30*mib)
	var places []*Entry
	step := func(name string, s float64, want uint64) {
		t.Helper()
		var sum uint64
		for _, e := range places {
			if slices.Contains(l.admitted, e) {
				sum += l.charge(e, at(s))
			}
		}
		r := l.Report("backends", 0, nil, at(s))
		var counted uint64
		for _, c := range r.Counters {
			counted += c.Bytes
		}
		if r.Work != work || r.Floor != FloorBytes || r.Used != want || r.Used != sum ||
			free(l, s) != work-FloorBytes-want || counted > r.Used {
			t.Fatalf("%s: work %d, floor %d, used %d, free %d, counted %d; want floor %d, used %d (the charges' sum %d), "+
				"free %d", name, r.Work, r.Floor, r.Used, free(l, s), counted, FloorBytes, want, sum, work-FloorBytes-want)
		}
	}
	step("before the first boot", 0, 0)

	// A first session boots the person's VM: it holds a session's
	// allowance and the VM's own, then the VM's reading alone.
	m := NewMachine("backends", "ath_a", "vm-a")
	a := inVM(m, "p1")
	places = append(places, m, a)
	admitted(t, l.Place(a, at(1)), a)
	step("a first session's start", 1, first)
	l.Spawned(m, at(2))
	l.Read(m, 200*mib, false, 0, at(2))
	l.Spawned(a, at(3))
	l.Read(a, 90*mib, false, 0, at(3))
	step("the VM starting", 5, first)
	l.Read(m, 450*mib, false, 0, at(13.5))
	step("the VM's reading", 13.5, 450*mib)

	// A second session joins: its start holds its allowance above the VM's
	// reading, then the VM's reading is the charge, its sessions' never
	// added.
	b := inVM(m, "p2")
	places = append(places, b)
	admitted(t, l.Place(b, at(14)), b)
	step("a second session's start", 14.5, 450*mib+Allowance(Session))
	l.Spawned(b, at(14.5))
	l.Read(b, 60*mib, false, 0, at(15))
	l.Read(m, 900*mib, false, 0, at(25))
	l.Read(a, 95*mib, false, 0, at(25))
	step("two sessions in the VM", 25, 900*mib)

	// Pressure: another person's first start does not fit beside the VM
	// while its sessions live, is refused at the wait's end, and the busy
	// VM is never asked to give way.
	o := NewMachine("backends", "ath_b", "vm-b")
	c := inVM(o, "q1")
	if ev := l.Place(c, at(26)); len(ev.Admitted) != 0 || len(ev.GiveWay) != 0 {
		t.Fatalf("another person's start beside a busy VM: %+v", ev)
	}
	ev := l.Tick(at(26 + RoomWait.Seconds()))
	if len(ev.Refused) != 1 || ev.Refused[0].Entry != c || ev.Refused[0].Held.Need != first ||
		ev.Refused[0].Held.Free != work-FloorBytes-900*mib || len(ev.Refused[0].Held.Mine) != 0 {
		t.Fatalf("another person's start at a full pool: %+v, want refused needing %d", ev, first)
	}
	step("a start refused", 26+RoomWait.Seconds(), 900*mib)
	// The first person's sessions end; their VM, at rest, gives way to the
	// other person's start, which is admitted once it is released.
	l.Drop(a, at(45))
	l.Drop(b, at(45))
	d := inVM(o, "q2")
	places = append(places, o, d)
	if ev := l.Place(d, at(46)); !slices.Equal(ev.GiveWay, []*Entry{m}) || len(ev.Admitted) != 0 {
		t.Fatalf("a start at a full pool beside an idle VM: %+v, want that VM asked", ev)
	}
	l.Ending(m, at(46.5))
	admitted(t, l.Drop(m, at(47)), d)
	step("the idle VM released, the other's start admitted", 47, first)

	// The last release: with the other VM's session and VM gone, what is
	// free is what it was before the first boot.
	l.Spawned(o, at(48))
	l.Read(o, 300*mib, false, 0, at(48))
	l.Spawned(d, at(48))
	l.Drop(d, at(70))
	l.Ending(o, at(70))
	l.Drop(o, at(71))
	step("every VM released", 71, 0)
	if got := free(l, 71); got != work-FloorBytes {
		t.Fatalf("after the last release %d is free, want %d as before the first boot", got, work-FloorBytes)
	}
}

// A refusal names the asking person's own computer as theirs and another
// person's only inside everyone else's sum: no holding of another's VM, its
// computer or its sessions, is in the asking person's account.
func TestARefusalHoldsAnotherPersonsComputerInOthersAlone(t *testing.T) {
	l := New(2048*mib, false)
	ma := NewMachine("backends", "ath_a", nil)
	a := inVM(ma, "pa")
	spawned(t, l, a, 0, 100*mib)
	l.Spawned(ma, at(0))
	l.Read(ma, 900*mib, false, 0, at(20))
	mb := NewMachine("backends", "ath_b", nil)
	b := inVM(mb, "pb")
	spawned(t, l, b, 20, 60*mib)
	l.Spawned(mb, at(20))
	l.Read(mb, 500*mib, false, 0, at(40))
	l.Read(ma, 900*mib, false, 0, at(40))
	c := inVM(mb, "pc")
	c.AthanorMax = 600 * mib
	if ev := l.Place(c, at(41)); len(ev.Admitted) != 0 {
		t.Fatalf("a start past its person's ceiling was admitted: %+v", ev)
	}
	ev := l.Tick(at(41).Add(RoomWait + time.Second))
	if len(ev.Refused) != 1 {
		t.Fatalf("the start past its ceiling was not refused: %+v", ev)
	}
	h := ev.Refused[0].Held
	want := []Holding{{Kind: ComputerKind, Bytes: 440 * mib}, {Kind: "program", Subject: "pb", Bytes: 60 * mib}}
	slices.SortFunc(h.Mine, func(x, y Holding) int { return cmp.Compare(x.Kind+x.Subject, y.Kind+y.Subject) })
	if !slices.Equal(h.Mine, want) || h.Others != 900*mib {
		t.Fatalf("B's refusal holds %+v and others %d MiB, want B's session and computer %+v and A's VM, 900 MiB, as others",
			h.Mine, h.Others/mib, want)
	}
}

// A computer's day measures its use, never a start's room: its counter's
// MiB-milliseconds and its most at once are the VM's readings less its
// session's, though a report before its first reading held the start's
// allowance as its bytes now.
func TestAComputersDayMeasuresItsUseNotItsStartsRoom(t *testing.T) {
	l := New(4096*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	a := inVM(m, "pa")
	admitted(t, l.Place(a, at(0)), a)
	l.Spawned(m, at(0))
	l.Spawned(a, at(0))
	l.Report("backends", 0, nil, at(0))
	l.Read(a, 90*mib, false, 0, at(1))
	l.Read(m, 200*mib, false, 0, at(1))
	l.Read(m, 200*mib, false, 0, at(2))
	var found bool
	for _, c := range l.Report("backends", 0, nil, at(2)).Counters {
		if c.Kind == ComputerKind {
			found = true
			if c.MiBMs != 110*1000 || c.MeasuredMs != 1000 || c.PeakBytes != 110*mib {
				t.Fatalf("the computer's day measured %d MiB-ms over %d ms, at most %d MiB; want 110 MiB for 1 s, at most 110 MiB",
					c.MiBMs, c.MeasuredMs, c.PeakBytes/mib)
			}
		}
	}
	if !found {
		t.Fatal("no counter of the computer")
	}
}

// An ending computer's counter holds its charge until its release: its
// session released first, the person's counters are still its charge.
func TestAnEndingComputersCounterHoldsItsChargeUntilItsRelease(t *testing.T) {
	l := New(4096*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	a := inVM(m, "pa")
	admitted(t, l.Place(a, at(0)), a)
	l.Spawned(m, at(0))
	l.Spawned(a, at(0))
	l.Read(a, 100*mib, false, 0, at(21))
	l.Read(m, 900*mib, false, 0, at(21))
	l.Ending(m, at(22))
	l.Drop(a, at(23))
	r := l.Report("backends", 0, nil, at(24))
	var sum uint64
	for _, c := range r.Counters {
		sum += c.Bytes
	}
	if r.Used != 900*mib || sum != r.Used {
		t.Fatalf("an ending computer charged %d MiB, its person's counters %d MiB", r.Used/mib, sum/mib)
	}
}

// A refusal's others are the others' own charges: a session's reading past
// its VM's charge, in the asking person's account, takes nothing from them.
func TestARefusalsOthersAreTheOthersChargesAlone(t *testing.T) {
	l := New(4096*mib, false)
	m := NewMachine("backends", "ath_a", nil)
	a := inVM(m, "pa")
	admitted(t, l.Place(a, at(0)), a)
	l.Spawned(m, at(0))
	l.Spawned(a, at(0))
	neighbour := session("ath_b", "pb")
	spawned(t, l, neighbour, 0, 200*mib)
	l.Read(neighbour, 200*mib, false, 0, at(20))
	l.Read(m, 500*mib, false, 0, at(20))
	l.Read(a, 600*mib, false, 0, at(20.2))
	ask := inVM(m, "pc")
	ask.AthanorMax = 1
	ev := l.Place(ask, at(20.3))
	if len(ev.Refused) != 1 {
		t.Fatalf("the start past its ceiling was not refused: %+v", ev)
	}
	if h := ev.Refused[0].Held; h.Others != 200*mib {
		t.Fatalf("the neighbour is charged 200 MiB, and the refusal says others hold %d MiB: %+v", h.Others/mib, h)
	}
}

// running is a person's VM with a session in it, its starts' time past at
// 20 s and its reading bytes.
func running(t *testing.T, l *Ledger, athanor string, bytes uint64) *Entry {
	t.Helper()
	m := NewMachine("backends", athanor, "vm-"+athanor)
	e := inVM(m, "p-"+athanor)
	admitted(t, l.Place(e, at(0)), e)
	l.Spawned(m, at(0))
	l.Spawned(e, at(0))
	l.Read(m, bytes, false, 0, at(20))
	return m
}

// A VM grows by its ask, once what it asks to hold fits beside every
// charge: it is charged that for a start's allowance's time, then its
// reading, and may hold it still. Less it may hold at once.
func TestAVMGrowsToWhatItAsksAndIsChargedByItsReadingAfter(t *testing.T) {
	l := New(4096*mib, false)
	m := running(t, l, "ath_a", 400*mib)
	if got, want := m.Room(), 384*mib+MachineBytes; got != want {
		t.Fatalf("a VM started with one session may hold %d, want its start's %d", got, want)
	}
	if ev := l.Grow(m, 2048*mib, at(20)); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != 2048*mib {
		t.Fatalf("an ask there is room for: %+v, may hold %d", ev, m.Room())
	}
	if got := used(l, 29); got != 2048*mib {
		t.Fatalf("while its programs take what it was given the VM is charged %d", got)
	}
	l.Read(m, 500*mib, false, 0, at(30.5))
	if got := used(l, 30.5); got != 500*mib {
		t.Fatalf("after its time the VM is charged %d, want its reading", got)
	}
	if ev := l.Grow(m, 1024*mib, at(31)); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != 1024*mib || used(l, 31) != 500*mib {
		t.Fatalf("giving back: %+v, may hold %d, charged %d", ev, m.Room(), used(l, 31))
	}
}

// Growth is running work's: it is settled ahead of a start that waits, by
// what no one holds, and never by what another's work does.
func TestAVMGrowsAheadOfAStartAndNeverIntoAnothersRoom(t *testing.T) {
	l := New(2048*mib, false)
	m := running(t, l, "ath_a", 500*mib)
	other := running(t, l, "ath_b", 900*mib)
	waits := inVM(NewMachine("backends", "ath_c", nil), "p1")
	if ev := l.Place(waits, at(20)); len(ev.Admitted) != 0 {
		t.Fatalf("a start with %d free was admitted", free(l, 20))
	}
	if ev := l.Grow(m, 1050*mib, at(20)); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != 1050*mib || len(ev.Admitted) != 0 {
		t.Fatalf("growth beside a waiting start: %+v, may hold %d", ev, m.Room())
	}
	// Less than a step of growth is free, and what the other holds stands.
	if ev := l.Grow(m, 1600*mib, at(21)); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != 1050*mib {
		t.Fatalf("growth into what another person's VM holds: %+v, may hold %d", ev, m.Room())
	}
	if got := l.charge(other, at(21)); got != 900*mib {
		t.Fatalf("the other person's VM is charged %d", got)
	}
}

// Another person's work counts at what it is charged, as for a start, not at
// all it may hold: what no one holds is there for a program that needs it.
// Two that grow in the same moment never take the same room.
func TestAVMGrowsByWhatNoOneHolds(t *testing.T) {
	l := New(4096*mib, false)
	m := running(t, l, "ath_a", 500*mib)
	other := running(t, l, "ath_b", 400*mib)
	l.Grow(other, 3000*mib, at(20))
	if ev := l.Grow(m, 1500*mib, at(20)); m.Room() != 4096*mib-3000*mib-GrowSpareBytes {
		t.Fatalf("beside a VM just let hold 3,000 MiB: %+v, may hold %d", ev, m.Room())
	}
	l.Read(m, 500*mib, false, 0, at(35))
	l.Read(other, 400*mib, false, 0, at(35))
	if ev := l.Grow(m, 3500*mib, at(35)); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != 3500*mib {
		t.Fatalf("beside a VM that may hold 3,000 MiB and holds 400: %+v, may hold %d", ev, m.Room())
	}
}

// What a program that ended held is there for another person's at the VM's
// next reading, though its person started others at once: each start holds
// its own allowance for its time, above what the VM then reads. A lesser
// reading frees nothing.
func TestWhatAnEndedProgramHeldIsFreeAtTheNextReading(t *testing.T) {
	l := New(4832*mib, false)
	m := running(t, l, "ath_a", 3300*mib)
	other := running(t, l, "ath_b", 700*mib)
	l.Drop(l.admitted[slices.IndexFunc(l.admitted, func(e *Entry) bool { return e.Machine == m })], at(20))
	for _, subject := range []string{"p1", "p2"} {
		next := inVM(m, subject)
		admitted(t, l.Place(next, at(20)), next)
		l.Spawned(next, at(20))
	}
	before := other.Room()
	l.Read(m, 300*mib, true, 0, at(21))
	if ev := l.Grow(other, 3000*mib, at(21)); !slices.Equal(ev.Settled, []*Entry{other}) || other.Room() != before {
		t.Fatalf("beside a VM last read whole at 3,300 MiB with two starts: %+v, may hold %d, want %d", ev, other.Room(), before)
	}
	l.Read(m, 300*mib, false, 0, at(22))
	if ev := l.Grow(other, 3000*mib, at(22)); !slices.Equal(ev.Settled, []*Entry{other}) || other.Room() != 3000*mib {
		t.Fatalf("once that VM reads 300 MiB: %+v, may hold %d", ev, other.Room())
	}
	if got, want := l.charge(m, at(29)), uint64((300+2*384)*mib); got != want {
		t.Fatalf("while its two starts' time runs that VM is charged %d MiB, want %d", got/mib, want/mib)
	}
}

// Where there is not room for all a VM asks, it may hold as much more as
// there is.
func TestAVMGrowsByWhatThereIs(t *testing.T) {
	l := New(2048*mib, false)
	m := running(t, l, "ath_a", 500*mib)
	running(t, l, "ath_b", 1000*mib)
	if ev := l.Grow(m, 1600*mib, at(20)); len(ev.Settled) != 1 || m.Room() != 1048*mib-GrowSpareBytes {
		t.Fatalf("growth past what is free: %+v, may hold %d, want all the other leaves but the pool's own", ev, m.Room())
	}
}

// With no room, idle work is asked to give way, and the VM grows once it
// has.
func TestIdleWorkGivesWayToAVMThatGrows(t *testing.T) {
	l := New(2048*mib, false)
	m := running(t, l, "ath_a", 1000*mib)
	idle := NewMachine("backends", "ath_b", "vm-b")
	last := inVM(idle, "p2")
	l.Read(m, 1000*mib, false, 0, at(20))
	admitted(t, l.Place(last, at(20)), last)
	l.Spawned(idle, at(20))
	l.Spawned(last, at(20))
	l.Read(idle, 1000*mib, false, 0, at(21))
	l.Drop(last, at(22))
	if ev := l.Grow(m, 1800*mib, at(31)); len(ev.Settled) != 1 || m.Room() != 1048*mib-GrowSpareBytes {
		t.Fatalf("growth with 48 MiB free: %+v, may hold %d", ev, m.Room())
	}
	if ev := l.Grow(m, 1800*mib, at(31)); len(ev.Settled) != 0 || !slices.Equal(ev.GiveWay, []*Entry{idle}) {
		t.Fatalf("growth in a full pool: %+v, want the idle VM asked to give way", ev)
	}
	l.Ending(idle, at(31))
	if ev := l.Drop(idle, at(33)); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != 1800*mib {
		t.Fatalf("once the idle VM has gone: %+v, may hold %d", ev, m.Room())
	}
}

// An ask no room is coming for is settled at once and changes nothing, so
// its person's other programs are not held up with the one that needs more.
// While idle work asked to give way is still leaving it waits, as long as a
// start would.
func TestAnAskWaitsOnlyWhileIdleWorkIsLeaving(t *testing.T) {
	l := New(1500*mib, false)
	m := running(t, l, "ath_a", 700*mib)
	running(t, l, "ath_b", 760*mib)
	before := m.Room()
	if ev := l.Grow(m, 1400*mib, at(20)); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != before {
		t.Fatalf("an ask with 40 MiB free and nothing at rest: %+v, may hold %d, want %d", ev, m.Room(), before)
	}

	l = New(1500*mib, false)
	m = running(t, l, "ath_a", 700*mib)
	idle := running(t, l, "ath_b", 760*mib)
	last := l.admitted[slices.IndexFunc(l.admitted, func(e *Entry) bool { return e.Machine == idle })]
	l.Drop(last, at(20))
	if ev := l.Grow(m, 1400*mib, at(20)); len(ev.Settled) != 0 || !slices.Equal(ev.GiveWay, []*Entry{idle}) {
		t.Fatalf("an ask beside a VM at rest: %+v, want it asked to give way", ev)
	}
	l.Ending(idle, at(21))
	if ev := l.Tick(at(20 + RoomWait.Seconds() - 1)); len(ev.Settled) != 0 {
		t.Fatalf("while the VM at rest is still leaving: %+v", ev)
	}
	if ev := l.Tick(at(20 + RoomWait.Seconds())); !slices.Equal(ev.Settled, []*Entry{m}) || m.Room() != before {
		t.Fatalf("a start's wait later: %+v, may hold %d, want %d", ev, m.Room(), before)
	}
}

// The work's files leave the spare of the pool free, and programs that hold
// more than that leaves are slowed only as far beyond what they hold, never
// past where the pool ends: what a VM was let hold counts from its answer,
// and no longer than until it is read.
func TestTheWorkIsSlowedForItsFilesAndNotForWhatItHolds(t *testing.T) {
	work := uint64(4096 * mib)
	l := New(work, false)
	m := NewMachine("backends", "ath_a", nil)
	is := func(when string, want uint64) {
		t.Helper()
		if got := l.SlowAt(); got != want {
			t.Fatalf("%s: slowed beyond %d MiB, want %d", when, got/mib, want/mib)
		}
	}
	is("nothing held", work-GrowSpareBytes)
	spawned(t, l, inVM(m, "p1"), 0, 80*mib)
	l.Spawned(m, at(0))
	is("a VM that boots", work-GrowSpareBytes)
	l.Read(m, 1000*mib, false, 0, at(11))
	is("a VM that holds little", work-GrowSpareBytes)
	host := session("ath_c", "p3")
	l.admit(host, at(11))
	l.Read(host, 2900*mib, false, 0, at(11))
	is("a VM and a place on the host", work-GrowSpareBytes)
	l.Read(m, 1080*mib, false, 0, at(12))
	l.Read(host, 2930*mib, false, 0, at(12))
	is("programs near the pool's end", 4010*mib+GrowSpareBytes)
	l.Read(host, 2700*mib, false, 0, at(12))
	is("a program that gave some back", work-GrowSpareBytes)
	if l.Grow(m, 1300*mib, at(13)); m.Room() != 1300*mib {
		t.Fatalf("the VM may hold %d MiB", m.Room()/mib)
	}
	is("a VM let hold more", 4000*mib+GrowSpareBytes)
	l.Read(m, 1020*mib, false, 0, at(14))
	is("a VM that took less of it", work-GrowSpareBytes)
	l.Read(m, 1390*mib, false, 0, at(15))
	is("a pool full of programs", work)
}

// Where a floor is kept its room is no part of the pool that work ends at,
// nor what the floor's role's runners take beyond it.
func TestTheWorkIsSlowedBelowWhatTheFloorsRoleLeavesIt(t *testing.T) {
	work := uint64(4096 * mib)
	l := New(work, true)
	if got, want := l.SlowAt(), work-FloorBytes-GrowSpareBytes; got != want {
		t.Fatalf("beside an empty floor: slowed beyond %d MiB, want %d", got/mib, want/mib)
	}
	runner := &Entry{Role: "runtime", Floor: true, Kind: "run"}
	l.admit(runner, at(0))
	l.Read(runner, FloorBytes+500*mib, false, 0, at(0))
	if got, want := l.SlowAt(), work-FloorBytes-500*mib-GrowSpareBytes; got != want {
		t.Fatalf("beside runners past the floor: slowed beyond %d MiB, want %d", got/mib, want/mib)
	}
}
