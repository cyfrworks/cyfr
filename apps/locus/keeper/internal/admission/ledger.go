// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package admission

import (
	"slices"
	"time"
)

// Entry is one place in the ledger, from its `place` to its release. The
// keeper's place holds it; the ledger reads and writes it only under the
// keeper's lock, as every Ledger method runs.
type Entry struct {
	// Role is the name of the role whose place it is, and Floor whether
	// that role keeps the warm floor: only its runners are the floor's.
	Role  string
	Floor bool
	// Kind, Athanor and Subject are whose the place is at the moment.
	Kind, Athanor, Subject string
	// AthanorMax is the optional ceiling of the athanor's sessions on this
	// machine, a session's place's alone; 0 is none.
	AthanorMax uint64
	// Relay is what the pool is charged for the place's relay (RelayBytes) until
	// that has ended (RelayEnded), 0 for a place whose relay is no cost of the
	// pool. It is Locus's own process: no reading, no counter, no holding of a
	// refusal and no athanor's ceiling has it.
	Relay uint64
	// Ref is the keeper's own handle of the place.
	Ref any
	// Machine is the place of the person's VM a session runs in (NewMachine),
	// whose one charge holds it: the session is charged nothing of its own,
	// its readings, the guest's, are counted under its subject alone, and
	// the VM's charge beyond them is the VM's own (ComputerKind). nil for a
	// place on the host.
	Machine *Entry

	// vm says the place is a person's VM's own (NewMachine): the keeper's,
	// of ComputerKind, its counter its charge less its sessions' readings,
	// admitted with its first session.
	vm bool
	// room is, for a VM's place, what it may hold (Room): what its start
	// held at first, then what it was last given, at roomAt. asks is what
	// it waits to hold since asksAt, 0 for nothing.
	room, asks     uint64
	roomAt, asksAt time.Time
	// holds counts, for a VM's place, the folder operations that hold it
	// (Hold): a VM held is not at rest.
	holds int
	// stirredAt is, for a VM's place, when work last came to it (Stir), at
	// rest or not, or went on in it (Restored). taken is that something of it is taken since it went
	// quiet (Lend) and it has not everything back (Restored), and wakes that
	// work came to it since. lent is what it was asked to give back of what
	// it is charged, and refill what it may take again of that since
	// refillAt, above refillBase, what it was measured to hold then or the
	// lowest whole reading since; 0 while nothing of it is reserved.
	stirredAt    time.Time
	taken, wakes bool
	lent         uint64
	// measured is the most a VM may hold by its readings alone, whatever is
	// reserved beside: a whole one says it, a lesser one only raises it, and
	// what it takes again of what a whole one had shown gone is added to it.
	// shown is how much of the loan a whole reading has accounted for.
	// refillFloor carries the prior measurement and the part of the loan
	// shown gone into the wake.
	measured, shown uint64
	// sleeps says a VM may be put to sleep where its room is needed
	// (Sleeps), and asleep that it is (Slept): it holds nothing, and lent is
	// all it takes again to run.
	// wakeful says that it was not put to sleep when it was to be, and is not
	// tried again before work has come to it (Comes).
	sleeps, asleep, wakeful         bool
	refill, refillBase, refillFloor uint64
	refillAt                        time.Time
	// epoch tracks changes to the loan and its return. wake
	// distinguishes the return of memory from changes to the loan alone.
	// slept counts its sleeps: each VMM's group reads from nothing.
	epoch, wake, slept uint64
	// base is, for a session in a VM, the VM's reading at the session's
	// admission, or the lowest whole one since: while its allowance's time
	// runs, the VM is charged at least that and the allowances of its
	// sessions still starting.
	base       uint64
	admittedAt time.Time

	admitted bool
	ending   bool
	// rests says a session's program waits for its next work (Rest).
	rests bool
	// asked says it was asked to give way, and askedAt when it first was since
	// it is at rest: a VM's from the ask of its sessions on, zero for none.
	asked     bool
	askedAt   time.Time
	placedAt  time.Time
	spawnedAt time.Time
	// assignedAt is its last assign, or its place while it had none; a
	// session's and a VM's at rest, since when it is.
	assignedAt time.Time
	// left is what the sessions that last gave way in a VM at work held, at
	// leftAt: its readings may not show yet that it is given back.
	left    uint64
	leftAt  time.Time
	reading uint64
	lesser  bool
	readAt  time.Time
	// last is its last charge at a reading, a VM's without what it may take
	// again, which a place without a fresh one is never charged under; frozen
	// is an ending's charge.
	last   uint64
	frozen uint64
	// counted is the counter its latest reading is in, countedBytes the
	// bytes it put there and countedMeasured the part its readings measure;
	// nil before its first reading, or uncounted.
	counted         *counter
	countedBytes    uint64
	countedMeasured uint64
	// cpuSeen is its group's processor time at its last reading, in
	// microseconds: a VM's its VMM's. For a VM, cpuSessions is what of it
	// its sessions were counted and cpuOwn what it was counted itself
	// (Read).
	cpuSeen, cpuSessions, cpuOwn uint64
}

// Admitted says the place was given room.
func (e *Entry) Admitted() bool { return e.admitted }

// Room is what a VM may hold: what it was admitted with, and since then what
// it last asked to hold that there was room for (Ledger.Grow).
func (e *Entry) Room() uint64 { return e.room }

// NewMachine is the place of athanor's VM, which role's sessions of that
// athanor run in: each such session's place names it as its Machine before
// it is placed. It may be placed alone, for a folder's reset or
// retirement: then it waits for its own allowance's room as any start
// waits, and its sessions join it after. Its kind is ComputerKind, which
// is no place's kind (Kinds): the host is charged once for the VM, by its
// reading, its sessions' readings are subjects under it, never added to
// it, and its own counter and a refusal's holding of it are its charge
// less those readings (computerBytes), so the person's counters together
// are the VM's charge. It is admitted with the first of
// its sessions that is, its own allowance, MachineBytes, beside that
// session's, charged from then until AllowanceFor after its Spawned, the
// VMM's start; from there it grows by Grow. Drop takes it out at the VM's
// release.
func NewMachine(role, athanor string, ref any) *Entry {
	return &Entry{Role: role, Kind: ComputerKind, Athanor: athanor, Ref: ref, vm: true}
}

// IsMachine says the place is a person's VM's own.
func (e *Entry) IsMachine() bool { return e.vm }

func (e *Entry) class() Class { return Kinds[e.Kind] }

// startNeed is the room e's start needs beside its relay's: its class's
// allowance, and the VM's own beside it for a session whose VM is not yet admitted, the start
// that boots it, or what a VM gave back while it was quiet, which it takes
// again before the session runs (owed); a VM placed alone, booted for a
// folder's reset or retirement, its own alone; and one asleep, that is to
// wake, all it takes to run.
func (e *Entry) startNeed() uint64 {
	if e.vm {
		if e.asleep {
			return e.lent
		}
		return MachineBytes
	}
	need := Allowance(e.class())
	if e.Machine != nil && !e.Machine.admitted {
		need += MachineBytes
	}
	return need + e.owed()
}

// owed is what the VM of e, a session's place, gave back and no work has
// had reserved again.
func (e *Entry) owed() uint64 {
	if m := e.Machine; m != nil && m.refill == 0 {
		return m.lent
	}
	return 0
}

// refilling says the VM e may still be taking again what it had given back:
// until it has it all, and for AllowanceFor from when it was reserved.
func (e *Entry) refilling(now time.Time) bool {
	return e.refill > 0 && (e.lent > 0 || now.Before(e.refillAt.Add(AllowanceFor)))
}

// fresh says it is a runner of the floor's role never given work: warm
// and no athanor's.
func (e *Entry) fresh() bool { return e.Floor && e.Kind == "warm" && e.Athanor == "" }

// Held says what holds a pool that refuses a start: what the start needs,
// what is free, the charges of the start's athanor (its subject only where
// the place is the asking role's) and the sum of everyone else's.
type Held struct {
	Need   uint64
	Free   uint64
	Mine   []Holding
	Others uint64
}

// Holding is one place of the start's athanor in a Held.
type Holding struct {
	Kind    string
	Subject string
	Bytes   uint64
}

// Refusal is a start refused for room.
type Refusal struct {
	Entry *Entry
	Held  Held
}

// Events are what one step of the ledger asks the keeper to send: VMs whose
// ask to hold more or less is settled, which each may now hold its Room;
// places admitted, starts refused, and work at rest asked to give way, each
// in order.
type Events struct {
	Settled  []*Entry
	Admitted []*Entry
	Refused  []Refusal
	GiveWay  []*Entry
}

func (ev *Events) merge(o Events) {
	ev.Settled = append(ev.Settled, o.Settled...)
	ev.Admitted = append(ev.Admitted, o.Admitted...)
	ev.Refused = append(ev.Refused, o.Refused...)
	ev.GiveWay = append(ev.GiveWay, o.GiveWay...)
}

// Ledger is the one admission of a machine's Locus work (plan 2.9): every
// role's places, charged against W, with F kept apart where a role keeps
// the floor, and what it counts of who used what (counters). It keeps no
// clock of its own: every step is given its now.
type Ledger struct {
	work      uint64
	floorKept bool
	admitted  []*Entry
	waiting   []*Entry
	counters  counters
	// shortSince is since when every step has left work waiting for room in
	// W, zero for none.
	shortSince time.Time
}

// New is the ledger of a pool of work W, F kept apart where floorKept.
func New(work uint64, floorKept bool) *Ledger {
	return &Ledger{work: work, floorKept: floorKept, counters: newCounters()}
}

// Work is W.
func (l *Ledger) Work() uint64 { return l.work }

func (l *Ledger) floor() uint64 {
	if l.floorKept {
		return FloorBytes
	}
	return 0
}

// charge is e's charge at now: the larger of reading and allowance during
// the allowance's time, then the reading; a place whose reading is lesser,
// or that has none for StaleAfter, never under its allowance nor under its
// last charge; an ending's frozen charge.
func (l *Ledger) charge(e *Entry, now time.Time) uint64 {
	if e.ending {
		return e.frozen
	}
	switch {
	case e.vm:
		return l.machineCharge(e, now)
	case e.Machine != nil:
		return 0
	}
	allowance := Allowance(e.class())
	if e.spawnedAt.IsZero() || now.Before(e.spawnedAt.Add(AllowanceFor)) {
		return max(e.reading, allowance)
	}
	if e.unsure(now) {
		return max(e.reading, allowance, e.last)
	}
	return e.reading
}

// machineCharge is a VM's charge at now: the larger of its reading and
// what its starts under way hold. Each start holds, above its base, its
// allowance and those of every start of the VM admitted with or after it, so
// two starts in a VM hold what the same two hold on the host. Its base is
// the VM's reading at its own admission, or the lowest whole one since: what
// a program that ended held is no part of it from the VM's next reading. The
// VM's own start holds its own allowance above nothing, with every session's
// start beside it, from its admission until AllowanceFor after its VMM's
// start. A start is under way from its admission until AllowanceFor after its
// Spawned. A VM given room to grow holds that room for AllowanceFor. What a VM
// may take again of what it had given back counts as one start more, of that
// size (Stir), and once it is no longer reserved a VM is charged it by its
// readings alone. A reading that is lesser, or none for StaleAfter, is never
// under its last charge, nor under what it was measured to hold. What a VM was asked to give back is no part of this: only a
// reading says that the host has it.
func (l *Ledger) machineCharge(m *Entry, now time.Time) uint64 {
	charge := l.machineHolds(m, m.refilling(now), now)
	if m.unsure(now) {
		charge = max(charge, m.last)
	}
	return charge
}

// machineHolds is what the VM m is measured to hold at now, or its starts under
// way where that is more, and what it may take again with them where refilling
// says so.
func (l *Ledger) machineHolds(m *Entry, refilling bool, now time.Time) uint64 {
	var starting []*Entry
	for _, e := range l.admitted {
		if e.Machine == m && (e.spawnedAt.IsZero() || now.Before(e.spawnedAt.Add(AllowanceFor))) {
			starting = append(starting, e)
		}
	}
	// since is the allowances of the starts admitted at or after at, and
	// what the VM may take again since then.
	since := func(at time.Time) uint64 {
		var sum uint64
		if refilling && !m.refillAt.Before(at) {
			sum = m.refill
		}
		for _, e := range starting {
			if !e.admittedAt.Before(at) {
				sum += Allowance(e.class())
			}
		}
		return sum
	}
	var held uint64
	if m.spawnedAt.IsZero() || now.Before(m.spawnedAt.Add(AllowanceFor)) {
		held = MachineBytes + since(m.admittedAt)
	}
	if !m.roomAt.IsZero() && now.Before(m.roomAt.Add(AllowanceFor)) {
		held = max(held, m.room)
	}
	if refilling {
		held = max(held, m.refillBase+since(m.refillAt))
	}
	for _, e := range starting {
		held = max(held, e.base+since(e.admittedAt))
	}
	return max(m.measures(now), held)
}

// unsure says that e's last reading does not say all it holds at now: it is
// lesser, or none came for StaleAfter.
func (e *Entry) unsure(now time.Time) bool {
	return e.lesser || e.readAt.IsZero() || now.Sub(e.readAt) >= StaleAfter
}

// measures is what the VM e is measured to hold at now: its reading, or the most
// it may hold by its readings where the last does not say.
func (e *Entry) measures(now time.Time) uint64 {
	if e.unsure(now) {
		return max(e.reading, e.measured)
	}
	return e.reading
}

// computerBytes is what the VM m holds at now beyond its sessions'
// readings: its charge less them, never under 0. Their readings are the
// guest's, of their own groups there; what the guest holds besides, its
// own system and the pages its sessions map, is the VM's own, as is a
// start's allowance it holds while its time runs.
func (l *Ledger) computerBytes(m *Entry, now time.Time) uint64 {
	return sub(l.charge(m, now), l.sessionReadings(m))
}

// computerMeasured is what the VM m's reading measures beyond its
// sessions' readings: its use, where computerBytes is its charge, which
// may hold a start's room as well. A day's counter measures this alone.
func (l *Ledger) computerMeasured(m *Entry) uint64 {
	return sub(m.reading, l.sessionReadings(m))
}

// sessionReadings is the sum of the readings of the sessions admitted in
// the VM m.
func (l *Ledger) sessionReadings(m *Entry) uint64 {
	var readings uint64
	for _, e := range l.admitted {
		if e.Machine == m {
			readings += e.reading
		}
	}
	return readings
}

// sessionsIn is how many places are admitted in the VM m.
func (l *Ledger) sessionsIn(m *Entry) int {
	n := 0
	for _, e := range l.admitted {
		if e.Machine == m {
			n++
		}
	}
	return n
}

// inFloor is the floor's runners: the oldest fresh runners admitted, up
// to FloorRunners, where the floor is kept.
func (l *Ledger) inFloor() map[*Entry]bool {
	in := map[*Entry]bool{}
	if !l.floorKept {
		return in
	}
	for _, e := range l.admitted {
		if len(in) == FloorRunners {
			break
		}
		if e.fresh() && !e.ending {
			in[e] = true
		}
	}
	return in
}

// used is the sum of every charge outside the floor, each place's relay with it.
func (l *Ledger) used(in map[*Entry]bool, now time.Time) uint64 {
	var used uint64
	for _, e := range l.admitted {
		if !in[e] {
			used += l.charge(e, now) + e.Relay
		}
	}
	return used
}

func (l *Ledger) free(in map[*Entry]bool, now time.Time) uint64 {
	return sub(sub(l.work, l.floor()), l.used(in, now))
}

// SlowAt is what the work outside the floor's role may be charged for, its
// files among it, before the kernel slows it (cgroup.Tree's Slow): files
// alone then leave about GrowSpareBytes of the pool for what a program takes
// next. Where the work holds more than that leaves, memory the kernel cannot
// take back, it is GrowSpareBytes beyond what it holds, up to where the pool
// ends for it, the relays' part aside, so a program is slowed for what it
// takes at once and not for what it held at the last reading. A VM holds that
// reading, or what it was let hold (Grow) or take again (Stir) since the
// reading was begun.
func (l *Ledger) SlowAt() uint64 {
	var held, runners, relays uint64
	for _, e := range l.admitted {
		switch {
		case e.Machine != nil:
		case e.Floor:
			runners += e.reading + e.Relay
		case e.vm:
			holds := e.reading
			if e.roomAt.After(e.readAt) {
				holds = max(holds, e.room)
			}
			if e.refillAt.After(e.readAt) {
				holds = max(holds, e.refillBase+e.refill)
			}
			held += holds
		default:
			held += e.reading
			relays += e.Relay
		}
	}
	end := sub(l.work, max(l.floor(), runners)+relays)
	return min(max(sub(end, GrowSpareBytes), held+GrowSpareBytes), end)
}

// fillsFloor says e would be one of the floor's runners: a fresh runner
// while the floor has room for one. Its allowance is F, already held.
func (l *Ledger) fillsFloor(e *Entry, in map[*Entry]bool) bool {
	return l.floorKept && e.fresh() && len(in) < FloorRunners
}

// need is the room e needs beyond what is held for it.
func (l *Ledger) need(e *Entry, in map[*Entry]bool) uint64 {
	if l.fillsFloor(e, in) {
		return 0
	}
	return e.startNeed() + e.Relay
}

// sessions is the charge of the athanor's sessions: those on the host, and
// its VM's, which holds every one of its sessions there.
func (l *Ledger) sessions(athanor string, now time.Time) uint64 {
	var sum uint64
	for _, e := range l.admitted {
		if e.Athanor == athanor && (e.vm || e.class() == Session && e.Machine == nil) {
			sum += l.charge(e, now)
		}
	}
	return sum
}

// fitsWork says e's start fits what W leaves now.
func (l *Ledger) fitsWork(e *Entry, in map[*Entry]bool, now time.Time) bool {
	return e.startNeed()+e.Relay <= l.free(in, now)
}

// withinCeiling says e's start fits its athanor's own ceiling now.
func (l *Ledger) withinCeiling(e *Entry, now time.Time) bool {
	return e.AthanorMax == 0 || l.sessions(e.Athanor, now)+e.startNeed() <= e.AthanorMax
}

// everFits says e could fit in a pool holding nothing else, its VM's memory
// that was given back aside, which it had before.
func (l *Ledger) everFits(e *Entry) bool {
	if l.floorKept && e.fresh() {
		return l.work >= FloorBytes
	}
	need := e.startNeed() - e.owed()
	return need+e.Relay <= sub(l.work, l.floor()) && (e.AthanorMax == 0 || need <= e.AthanorMax)
}

// Place enters a new place at now. A refill of an empty place of the floor
// is admitted at once, outside the queue, since F holds it; any other
// start goes behind every start already waiting: admitted at once if it
// fits and nothing waiting for W is before it, refused at once if it could
// never fit, else left waiting, and the work at rest that covers what is
// short is asked to give way.
func (l *Ledger) Place(e *Entry, now time.Time) Events {
	e.placedAt, e.assignedAt = now, now
	if !l.everFits(e) {
		return Events{Refused: []Refusal{{Entry: e, Held: l.held(e, l.inFloor(), now)}}}
	}
	if l.fillsFloor(e, l.inFloor()) {
		l.admit(e, now)
		ev := l.step(now, false)
		ev.Admitted = append([]*Entry{e}, ev.Admitted...)
		return ev
	}
	l.waiting = append(l.waiting, e)
	return l.step(now, false)
}

// admit gives e room, at now: a session whose VM is not yet admitted
// admits it with it, in the same step, and one in a VM takes what the VM is
// measured to hold as its base and stirs it.
func (l *Ledger) admit(e *Entry, now time.Time) {
	if m := e.Machine; m != nil {
		if !m.admitted {
			m.room = e.startNeed()
			m.admitted, m.admittedAt, m.assignedAt = true, now, now
			l.admitted = append(l.admitted, m)
		}
		e.base = m.measures(now)
		l.Comes(m, now)
		if m.asleep {
			// Its start waited for all the VM takes to run, with its own.
			l.reserve(m, now)
		}
	}
	if e.vm {
		e.room = e.startNeed()
	}
	e.admitted, e.admittedAt = true, now
	l.admitted = append(l.admitted, e)
}

// Grow asks at now that the VM m hold bytes, its latest ask alone, which is
// settled once: less than it may hold is so at once; more, as soon as there
// is room (growable), before any start that waits, since it is running work;
// where there is not room for all of it, for as much as there is, at least
// GrowStepBytes; and where no room is coming (settle) it may hold what it
// could before. Idle work is asked to give way for it as for a start. An ask
// for more stirs the VM.
func (l *Ledger) Grow(m *Entry, bytes uint64, now time.Time) Events {
	if !m.admitted || m.ending {
		return Events{}
	}
	if bytes > m.room {
		l.Stir(m, now)
	}
	m.asks, m.asksAt = bytes, now
	return l.step(now, false)
}

// growable is the most the VM m may be let hold: what W has left beside
// every other charge, as for a start, and GrowSpareBytes.
func (l *Ledger) growable(m *Entry, in map[*Entry]bool, now time.Time) uint64 {
	return sub(l.work, l.floor()+l.used(in, now)-l.charge(m, now)+GrowSpareBytes)
}

// grow settles every VM's ask there is room for.
func (l *Ledger) grow(now time.Time) []*Entry {
	var settled []*Entry
	for _, m := range l.admitted {
		if m.asks == 0 || m.ending {
			continue
		}
		room := min(m.asks, l.growable(m, l.inFloor(), now))
		switch {
		case m.asks <= m.room:
			m.room = m.asks
		case room == m.asks || room >= m.room+GrowStepBytes:
			m.room, m.roomAt = room, now
		default:
			continue
		}
		m.asks = 0
		settled = append(settled, m)
	}
	return settled
}

// settle ends, once idle work has been asked to give way, the asks no room
// is coming for: an ask stands while work that leaves room behind is still
// leaving, as long as a start would wait for it. Its machine's programs are
// held up meanwhile.
func (l *Ledger) settle(now time.Time) []*Entry {
	leaving := slices.ContainsFunc(l.admitted, func(e *Entry) bool {
		return e.asked || e.ending && e.Machine == nil || now.Sub(e.leftAt) < StaleAfter
	})
	var settled []*Entry
	for _, m := range l.admitted {
		if m.asks > 0 && !m.ending && !(leaving && now.Sub(m.asksAt) < RoomWait) {
			m.asks = 0
			settled = append(settled, m)
		}
	}
	return settled
}

// Drop takes e out, waiting or admitted, at its drop or its release, its
// bytes out of their counter with it, a VM's last processor time no one
// was counted into its own, and admits what then fits.
// A session in a VM leaves it at rest from now when it was the last at work
// there; one that waited leaves the VM at rest since it was. A VM is dropped
// at its release, after every session in it.
func (l *Ledger) Drop(e *Entry, now time.Time) Events {
	l.waiting = slices.DeleteFunc(l.waiting, func(o *Entry) bool { return o == e })
	was, rested := e.admitted, e.Machine != nil && l.Rests(e.Machine)
	l.admitted = slices.DeleteFunc(l.admitted, func(o *Entry) bool { return o == e })
	if e.vm {
		l.counters.ran(e, sub(e.cpuSeen, e.cpuSessions+e.cpuOwn), now)
		e.cpuOwn = e.cpuSeen - e.cpuSessions
	}
	l.counters.withdraw(e, now)
	if m := e.Machine; m != nil && was {
		switch {
		case !rested && l.Rests(m):
			m.rested(now)
		case !rested && e.asked:
			if now.Sub(m.leftAt) >= StaleAfter {
				m.left = 0
			}
			m.left, m.leftAt = m.left+e.reading, now
		}
	}
	return l.step(now, false)
}

// RelayEnded says at now that e's relay is gone, or that e never had one: what the
// pool was charged for it is free, though e may hold its group for longer.
func (l *Ledger) RelayEnded(e *Entry, now time.Time) Events {
	if e.Relay == 0 {
		return Events{}
	}
	e.Relay = 0
	return l.step(now, false)
}

// Sessions is how many places are admitted in the VM m, at work or waiting.
func (l *Ledger) Sessions(m *Entry) int { return l.sessionsIn(m) }

// Rests says e is at rest: a runner kept for its athanor, a session whose
// program waits, or a VM admitted with no session at work in it or waiting
// for it and no folder's operation holding it. It is the one test of rest:
// only work at rest is asked to give way, and the keeper ends only a VM at
// rest, for room or idle.
func (l *Ledger) Rests(e *Entry) bool {
	if !e.vm {
		return e.rests || e.Floor && e.Kind == "warm" && e.Athanor != ""
	}
	in := func(o *Entry) bool { return o.Machine == e }
	return e.admitted && e.holds == 0 && !slices.ContainsFunc(l.waiting, in) &&
		!slices.ContainsFunc(l.admitted, func(o *Entry) bool { return in(o) && !o.rests })
}

// rested has e at rest from now, asked for nothing yet.
func (e *Entry) rested(now time.Time) {
	e.assignedAt, e.asked, e.askedAt = now, false, time.Time{}
}

// RestsFor is how long e has been at rest at now, 0 for one that is not: a
// VM since its last session's work was over.
func (l *Ledger) RestsFor(e *Entry, now time.Time) time.Duration {
	if !l.Rests(e) {
		return 0
	}
	return now.Sub(e.assignedAt)
}

// Rest says at now whether e's program waits for its next work: a session
// whose program does is at rest since, and so is its VM once every session of
// it is. One at work again is asked for nothing, and stirs its VM.
func (l *Ledger) Rest(e *Entry, rests bool, now time.Time) Events {
	if e.class() != Session || e.rests == rests {
		return Events{}
	}
	e.rests, e.asked = rests, false
	if rests {
		e.rested(now)
		if m := e.Machine; m != nil && l.Rests(m) {
			m.rested(now)
		}
	} else if e.Machine != nil {
		l.Comes(e.Machine, now)
	}
	return l.step(now, false)
}

// Hold holds the VM m for a folder's operation from now, admitted or not
// yet: until its LetGo it is not at rest.
func (l *Ledger) Hold(m *Entry, now time.Time) {
	m.holds++
	l.Comes(m, now)
}

// LetGo lets go of a hold of the VM m: one then at rest is at rest from
// now, as when its last session leaves, and the last of the VMs at rest to
// be asked to give way.
func (l *Ledger) LetGo(m *Entry, now time.Time) {
	m.holds--
	if l.Rests(m) {
		m.rested(now)
	}
}

// The keeper's own bounds of when a VM is taken memory from.
const (
	// QuietAfter is how long a VM is at rest, and no work has come to it,
	// before it is quiet.
	QuietAfter = 15 * time.Second
	// PressedAfter is how long work has waited for room in W without a
	// break before the pool is pressed.
	PressedAfter = 3 * time.Second
)

// Phase is where a VM stands between work and rest: whether what it holds
// may be taken from under it. Whatever takes something of a VM while it is
// quiet decides so in the step that reads its phase, says how much (Lend),
// and gives it back once it no longer is.
type Phase int

const (
	// Active is a VM that work is in or came to within QuietAfter, or came to
	// before it had back what was taken of it. It is to have all that is its
	// own, and work is sent to it once it has.
	Active Phase = iota
	// Awaited is a VM otherwise at rest that a start waits for, and nothing
	// else came to: nothing of it changes until the start has its room, what
	// the VM gave back within it. One that is ending is left so too.
	Awaited
	// Quiet is a VM at rest that nothing has come to for QuietAfter.
	Quiet
)

// Phase is the VM m's at now.
func (l *Ledger) Phase(m *Entry, now time.Time) Phase {
	switch {
	case m.ending:
		return Awaited
	case m.wakes || now.Sub(m.stirredAt) < QuietAfter:
		// Whatever waits beside it, and however long ago it came.
		return Active
	case l.Rests(m):
		if now.Sub(m.assignedAt) >= QuietAfter {
			return Quiet
		}
	case m.admitted && m.holds == 0 && !slices.ContainsFunc(l.admitted, func(e *Entry) bool { return e.Machine == m && !e.rests }):
		return Awaited
	}
	return Active
}

// Comes says that work of a person's comes to the VM m at now: it is stirred,
// and one that was not put to sleep before may be tried again.
func (l *Ledger) Comes(m *Entry, now time.Time) {
	m.wakeful = false
	l.Stir(m, now)
}

// Stir says work comes to the VM m at now, one at rest too: it is quiet no
// more until it has everything back (Restored), and what it gave back is
// reserved for it again before anything is sent there. It is running work, whose room it had before, so it waits for
// none; a start that is still to be admitted waits for it with its own
// (startNeed). A VM asleep has given its room up: it waits for it anew (Wake).
func (l *Ledger) Stir(m *Entry, now time.Time) {
	if m.taken && !m.wakes {
		m.epoch++
		m.wake++
	}
	m.stirredAt, m.wakes = now, m.taken
	if !m.asleep {
		l.reserve(m, now)
	}
}

// reserve holds for the VM m what it was asked to give back, where nothing
// holds it yet.
func (l *Ledger) reserve(m *Entry, now time.Time) {
	if m.lent == 0 || m.refill > 0 {
		return
	}
	m.refill, m.refillBase, m.refillAt = m.lent, m.measures(now), now
	m.refillFloor = max(m.measured, m.refillBase+m.shown)
	m.measured = m.refillFloor
}

// Lend says something of the quiet VM m is taken from under it, and that
// bytes in all are asked back of what it is charged, 0 where none are. It
// says what m may take once it is stirred and lowers no charge: what was
// asked back is free once a reading of m's group shows it gone.
func (l *Ledger) Lend(m *Entry, bytes uint64) {
	if !m.taken || bytes != m.lent {
		m.epoch++
	}
	if !m.taken {
		m.shown = 0
	}
	m.shown = min(m.shown, bytes)
	m.taken, m.lent, m.refill = true, bytes, 0
}

// Restored says the VM m has back at now everything that was taken of it: the
// work it was given back for goes on from now, so it is quiet no sooner than
// QuietAfter from here.
func (l *Ledger) Restored(m *Entry, now time.Time) {
	if m.taken {
		m.epoch++
		m.wake++
	}
	m.stirredAt, m.taken, m.wakes, m.lent = now, false, false, 0
}

// SleepAfter is how long a VM that may sleep is quiet before it does.
const SleepAfter = 3 * time.Minute

// Sleeps says whether the VM m may be put to sleep: one that may is asked to
// give way itself, its programs asleep with it, where one that may not has each
// of them asked to end.
func (l *Ledger) Sleeps(m *Entry, may bool) { m.sleeps = may }

// NotSlept says that the VM m was to be put to sleep and was not, with no work
// come to it: it is as one that may not until some does (Comes), whatever else
// stirs it, so its sessions are asked to end where its room is needed.
func (l *Ledger) NotSlept(m *Entry) { m.wakeful = true }

// maySleep says that the VM m is asked to give way with its sessions in it.
func (m *Entry) maySleep() bool { return m.sleeps && !m.wakeful }

// Called says that work came to the VM m, or waits for it, since something was
// taken of it (Lend).
func (l *Ledger) Called(m *Entry) bool { return m.wakes || !l.Rests(m) }

// MaySleep says that the VM m is to be put to sleep at now: it may be, it is at
// rest, a session waits in it and none is ending, and nothing came to it for
// SleepAfter or it was asked to give way.
func (l *Ledger) MaySleep(m *Entry, now time.Time) bool {
	if !m.maySleep() || m.asleep || m.ending || l.Called(m) || l.sessionsIn(m) == 0 ||
		slices.ContainsFunc(l.admitted, func(e *Entry) bool { return e.Machine == m && e.ending }) {
		return false
	}
	since := m.assignedAt
	if m.stirredAt.After(since) {
		since = m.stirredAt
	}
	return m.asked || now.Sub(since) >= SleepAfter
}

// Slept says that the VM m runs nowhere from now: its VMM is gone, and with it
// all it was charged, which other work has from here on. bytes is what it takes
// to run again. Its sessions stay in it, and hold nothing meanwhile.
func (l *Ledger) Slept(m *Entry, bytes uint64, now time.Time) Events {
	for _, e := range l.admitted {
		if e.Machine == m {
			e.base, e.reading = 0, 0
			l.counters.withdraw(e, now)
		}
	}
	l.counters.ran(m, sub(m.cpuSeen, m.cpuSessions+m.cpuOwn), now)
	l.counters.withdraw(m, now)
	m.cpuSeen, m.cpuSessions, m.cpuOwn = 0, 0, 0
	m.reading, m.lesser, m.readAt, m.last, m.measured, m.shown = 0, false, now, 0, 0, bytes
	m.roomAt, m.asks, m.asked, m.askedAt = time.Time{}, 0, false, time.Time{}
	m.asleep, m.taken, m.lent, m.refill = true, true, bytes, 0
	m.slept++
	return l.step(now, false)
}

// Wakes says that work came to the VM m, asleep, and it is to wake.
func (l *Ledger) Wakes(m *Entry) bool { return m.asleep && m.wakes }

// Wake asks at now for all the VM m, asleep, takes to run, behind every start
// that waits already: it is among the admitted once it has it, or among the
// refused, as a start is. One that has it, with a start of its own admitted
// since, is admitted at once.
func (l *Ledger) Wake(m *Entry, now time.Time) Events {
	if !m.asleep || slices.Contains(l.waiting, m) {
		return Events{}
	}
	m.placedAt = now
	if m.refill == 0 && !l.everFits(m) {
		m.wakes = false
		return Events{Refused: []Refusal{{Entry: m, Held: l.held(m, l.inFloor(), now)}}}
	}
	l.waiting = append(l.waiting, m)
	return l.step(now, false)
}

// Woke says that the VM m runs again from now, on what was held for it, which
// is held for AllowanceFor from here and until it has everything back.
func (l *Ledger) Woke(m *Entry, now time.Time) {
	m.asleep, m.readAt, m.refillAt = false, time.Time{}, now
}

// LongestQuiet is the quiet VMs that run at now, the longest at rest first.
func (l *Ledger) LongestQuiet(now time.Time) []*Entry {
	var quiet []*Entry
	for _, m := range l.admitted {
		if m.vm && !m.asleep && l.Phase(m, now) == Quiet {
			quiet = append(quiet, m)
		}
	}
	slices.SortStableFunc(quiet, func(a, b *Entry) int { return a.assignedAt.Compare(b.assignedAt) })
	return quiet
}

// Pressed says that work has waited for room in W for PressedAfter at now: a
// start its athanor's own ceiling allows, or a VM's ask to grow.
func (l *Ledger) Pressed(now time.Time) bool {
	return !l.shortSince.IsZero() && now.Sub(l.shortSince) >= PressedAfter
}

// Spawned starts e's allowance's time.
func (l *Ledger) Spawned(e *Entry, now time.Time) { e.spawnedAt = now }

// Sample records the VM's balloon state when a group read begins.
type Sample struct{ epoch, wake, lent, slept uint64 }

// Sample is taken under the ledger's lock before reading a VM's group.
func (l *Ledger) Sample(e *Entry) Sample {
	lent := e.lent
	if e.wakes {
		// A read begun during deflation can already include the memory.
		lent = 0
	}
	return Sample{epoch: e.epoch, wake: e.wake, lent: lent, slept: e.slept}
}

// Read records a reading made under the ledger's lock.
func (l *Ledger) Read(e *Entry, bytes uint64, lesser bool, cpu uint64, now time.Time) {
	l.ReadSample(e, l.Sample(e), bytes, lesser, cpu, now)
}

// ReadSample stores e's reading, its bytes and cpu, its group's processor time
// in microseconds since the group was made, and counts it: the time since
// its last reading is measured where it is within ReadingGap, and a first
// reading measures none. A VM's reading is its charge's, and its counter
// counts what the VM holds beyond its sessions' readings (computerBytes).
//
// Its processor time is counted by how much it grew since its last
// reading, whatever the gap, a first reading all of it: a place's group is
// made at its spawn. What a place used after its last reading is counted
// to no one, but in a VM. There each session is counted what its guest's
// reading grew, held to what of its VMM's latest reading no one was
// counted yet, and the VM itself what of its VMM's reading before that
// its sessions were not, which leaves them a reading's time to be read;
// at the VM's Drop, the rest of its VMM's last. So a person's counters of
// a VM together hold its VMM's processor time, none of it twice.
func (l *Ledger) ReadSample(e *Entry, sample Sample, bytes uint64, lesser bool, cpu uint64, now time.Time) {
	if e.asleep || e.Machine != nil && e.Machine.asleep || sample.slept != e.slept {
		return // begun before it slept, of a group that is gone
	}
	var gap time.Duration
	if !e.readAt.IsZero() {
		if since := now.Sub(e.readAt); since > 0 && since <= ReadingGap {
			gap = since
		}
	}
	if e.vm {
		ran := sub(e.cpuSeen, e.cpuSessions+e.cpuOwn)
		e.cpuOwn += ran
		e.cpuSeen = max(e.cpuSeen, cpu)
		crossed := sample.epoch != e.epoch
		e.reading, e.lesser, e.readAt = bytes, lesser || crossed, now
		e.measured = max(e.measured, bytes)
		switch {
		case !lesser && crossed && sample.wake != e.wake:
			// The sample omits memory the VM could have taken back since.
			implied := bytes + sample.lent
			e.measured = max(e.measured, implied)
			if e.refilling(now) {
				e.refillFloor = max(e.refillFloor, implied)
			}
		case !lesser && crossed:
			// The earlier step can show memory gone, but the wake already
			// accounts for what a whole reading previously showed.
			e.measured = max(e.measured, sub(bytes+sample.lent, e.shown))
		case !e.lesser:
			e.measured, e.shown = bytes, sample.lent
			for _, o := range l.admitted {
				if o.Machine == e {
					o.base = min(o.base, bytes)
				}
			}
			// Only a whole reading lowers what a refill is held above.
			e.refillBase = min(e.refillBase, bytes)
			if e.refilling(now) {
				e.measured = max(bytes, min(e.refillFloor, e.refillBase+e.refill))
			}
		}
		if !e.ending {
			// What is reserved of what it takes again lasts as long as that.
			last := l.machineHolds(e, false, now)
			if e.lesser {
				last = max(last, e.last)
			}
			e.last = last
		}
		l.counters.read(e, l.computerBytes(e, now), l.computerMeasured(e), gap, ran, now)
		return
	}
	ran := sub(cpu, e.cpuSeen)
	e.cpuSeen = max(e.cpuSeen, cpu)
	if m := e.Machine; m != nil {
		ran = min(ran, sub(m.cpuSeen, m.cpuSessions+m.cpuOwn))
		m.cpuSessions += ran
	}
	l.counters.read(e, bytes, bytes, gap, ran, now)
	e.reading, e.lesser, e.readAt = bytes, lesser, now
	e.last = l.charge(e, now)
}

// Assign gives e another kind of its class, athanor and subject: a runner
// given work leaves the floor and is charged by itself, and one at rest
// again may be asked to give way again, and its bytes go at once to the
// counter of whose it now is. An assign to another class, which would
// dodge the room and the ceiling its place was admitted by, changes
// nothing and answers false.
func (l *Ledger) Assign(e *Entry, kind, athanor, subject string, now time.Time) bool {
	if c, ok := Kinds[kind]; !ok || c != e.class() {
		return false
	}
	e.Kind, e.Athanor, e.Subject = kind, athanor, subject
	e.rested(now)
	l.counters.move(e, now)
	return true
}

// Killed counts a kill for memory at e's release at now, its cause an
// `exited`'s `memory` (KillCap, KillMachine or KillEither), in the counter
// of e's key on that day, made for it where e was never read.
func (l *Ledger) Killed(e *Entry, cause string, now time.Time) {
	l.counters.killed(e, cause, now)
}

// Report is the role's counters whose rev is past after, of the athanors that
// of says are asked about, all of them for nil, by rev, at most ReportCounters, beside the machine's
// numbers at now. Another role's counters are never in it. Each VM's counter is first brought to now,
// measuring nothing (computerBytes): its sessions' readings and its charge
// move between the VM's own readings, and a report holds the person's
// counters of a VM to its charge, as long as that charge stands, an ending
// VM's frozen one too. What its counter measures stays its last reading's.
func (l *Ledger) Report(role string, after uint64, of func(athanor string) bool, now time.Time) Report {
	for _, m := range l.admitted {
		if m.vm {
			l.counters.read(m, l.computerBytes(m, now), m.countedMeasured, 0, 0, now)
		}
	}
	page, next := l.counters.report(role, after, of)
	return Report{Work: l.work, Floor: l.floor(), Used: l.used(l.inFloor(), now), Counters: page, Next: next}
}

// Uncounted is how many uses went uncounted since the ledger was made,
// every counter held and none free to go.
func (l *Ledger) Uncounted() uint64 { return l.counters.uncounted }

// Ending freezes e's charge until it is free.
func (l *Ledger) Ending(e *Entry, now time.Time) {
	if !e.ending {
		e.frozen = l.charge(e, now)
		e.ending = true
	}
}

// Tick is the ledger's second: starts admitted as room came, those that
// waited RoomWait refused, and work at rest asked for what is still short,
// a pool with less than a program's allowance free among it. At a day's
// end each admitted place's bytes go to its counter of the new day, so a
// counter holding bytes changes at least daily, and only then are the
// counters past CounterKeep let go.
func (l *Ledger) Tick(now time.Time) Events {
	for _, e := range l.admitted {
		l.counters.move(e, now)
	}
	l.counters.sweep(now)
	return l.step(now, true)
}

func (l *Ledger) step(now time.Time, second bool) Events {
	ev := Events{Settled: l.grow(now)}
	// In arrival order for room in W: none passes a start that waits for W
	// before it. A start that fits W but not its athanor's own ceiling
	// steps aside, holding no one, and is admitted when its athanor's
	// charges allow. A start that would fill an empty place of the floor,
	// a fresh runner become the floor's, needs no room and passes all.
	var kept []*Entry
	blocked := false
	for _, e := range l.waiting {
		in := l.inFloor()
		switch {
		case l.fillsFloor(e, in) && l.work >= FloorBytes:
		case e.vm && e.asleep && e.refill > 0:
		case blocked || !l.fitsWork(e, in, now):
			blocked = true
			kept = append(kept, e)
			continue
		case !l.withinCeiling(e, now):
			kept = append(kept, e)
			continue
		}
		if e.vm && e.asleep {
			l.reserve(e, now)
		} else {
			l.admit(e, now)
		}
		ev.Admitted = append(ev.Admitted, e)
	}
	l.waiting = kept
	if second {
		// An ask covers what is short only in the tick it was sent: one
		// still standing at the next may be asked again. One that leaves
		// for it stays asked (leaving).
		for _, e := range l.admitted {
			e.asked = e.asked && e.ending
		}
	}
	in := l.inFloor()
	waiting := l.waiting[:0]
	for _, e := range l.waiting {
		if now.Sub(e.placedAt) >= RoomWait {
			if e.asleep {
				e.wakes = false // it sleeps on
			}
			ev.Refused = append(ev.Refused, Refusal{Entry: e, Held: l.held(e, in, now)})
			continue
		}
		waiting = append(waiting, e)
	}
	l.waiting = waiting
	ev.merge(Events{GiveWay: l.giveWay(in, now, second)})
	ev.merge(Events{Settled: l.settle(now)})
	switch {
	case !slices.ContainsFunc(l.waiting, func(e *Entry) bool { return l.withinCeiling(e, now) }) &&
		!slices.ContainsFunc(l.admitted, func(e *Entry) bool { return e.asks > 0 && !e.ending }):
		l.shortSince = time.Time{}
	case l.shortSince.IsZero():
		l.shortSince = now
	}
	return ev
}

// giveWay asks work at rest (Rests) to give way, longest at rest first,
// then fresh runners above the floor: enough of it to cover what the waiting
// starts need beyond what is free and what the VMs that wait to grow ask
// beyond what they may be let. A start over its athanor's own ceiling asks
// only that athanor's own programs that wait: no one else's goes for a start
// its own limit holds, whether W is short too or not. A second with less than
// a program's start needs free asks as much of what holds no program: one that
// waits goes for work that needs its place, never for room to spare.
func (l *Ledger) giveWay(in map[*Entry]bool, now time.Time, second bool) []*Entry {
	idle := l.idle(in)
	var asked []*Entry
	var need uint64
	for _, e := range l.waiting {
		if l.withinCeiling(e, now) {
			need += l.need(e, in)
			continue
		}
		own := slices.DeleteFunc(slices.Clone(idle), func(o *Entry) bool { return o.Athanor != e.Athanor || o.class() != Session })
		over := l.sessions(e.Athanor, now) + e.startNeed() - e.AthanorMax
		asked = append(asked, l.ask(own, sub(over, l.leaving(e.Athanor, now)), false, now)...)
	}
	short := sub(need, l.free(in, now))
	for _, m := range l.admitted {
		if m.asks > 0 && !m.ending && !l.Rests(m) {
			short += sub(m.asks, l.growable(m, in, now))
		}
	}
	for _, e := range l.admitted {
		if e.fresh() && !e.ending && !in[e] {
			idle = append(idle, e)
		}
	}
	leaving := l.leaving("", now)
	asked = append(asked, l.ask(idle, sub(short, leaving), true, now)...)
	const spare = sessionBytes + RelayBytes
	if second && need < spare {
		idle = slices.DeleteFunc(idle, func(e *Entry) bool { return e.rests || e.vm && l.sessionsIn(e) > 0 })
		asked = append(asked, l.ask(idle, sub(spare, l.free(in, now)+leaving), true, now)...)
	}
	return asked
}

// idle is the work at rest that is not yet ending, longest at rest first. A
// VM at rest is one piece of it, its waiting sessions with it: its end frees
// what it holds at once, where a VM that goes on shows what a session left
// only seconds later. One asleep holds nothing, nor does what waits in it.
func (l *Ledger) idle(in map[*Entry]bool) []*Entry {
	var idle []*Entry
	for _, e := range l.admitted {
		if !e.ending && !in[e] && !e.asleep && l.Rests(e) && (e.Machine == nil || !e.Machine.asleep && !l.Rests(e.Machine)) {
			idle = append(idle, e)
		}
	}
	slices.SortStableFunc(idle, func(a, b *Entry) int { return a.assignedAt.Compare(b.assignedAt) })
	return idle
}

// ask asks of idle, in its order, enough to cover short, and answers those
// not asked before. A VM is asked only once no session is left in it: until
// then its sessions are, each of which its role ends only if it still waits;
// one that may sleep is asked with them in it.
// Work that has not gone GiveWayFor after it was first asked covers nothing
// more, so the next is asked in its place. ofPool says that short is of W, to
// which each gives its relay's room back too, and not of an athanor's ceiling.
func (l *Ledger) ask(idle []*Entry, short uint64, ofPool bool, now time.Time) []*Entry {
	var asked []*Entry
	for _, e := range idle {
		if short == 0 {
			break
		}
		of := []*Entry{e}
		if e.vm && !e.maySleep() && l.sessionsIn(e) > 0 {
			of = slices.DeleteFunc(slices.Clone(l.admitted), func(o *Entry) bool { return o.Machine != e || o.ending })
		}
		for _, o := range append(of, e) {
			if o.askedAt.IsZero() {
				o.askedAt = now
			}
		}
		if e.goes(now) {
			short = sub(short, l.yields(e, ofPool, now))
		}
		for _, o := range of {
			if !o.asked {
				o.asked = true
				asked = append(asked, o)
			}
		}
	}
	return asked
}

// goes says that e, asked to give way, is still expected to have gone soon.
func (e *Entry) goes(now time.Time) bool { return now.Sub(e.askedAt) < GiveWayFor }

// yields is what e leaves behind by its end: its charge, or, for a session
// in a VM, which is charged nothing of its own, its reading; and to the pool its
// relay's room beside.
func (l *Ledger) yields(e *Entry, toPool bool, now time.Time) uint64 {
	switch {
	case e.Machine != nil:
		return e.reading
	case toPool:
		return l.charge(e, now) + e.Relay
	}
	return l.charge(e, now)
}

// leaving is what work asked to give way is still to leave behind, athanor's
// alone where one is named: what each that ends for it yields, while it goes,
// and what those gone held in a VM at work, until
// its readings show it.
func (l *Ledger) leaving(athanor string, now time.Time) uint64 {
	var bytes uint64
	for _, e := range l.admitted {
		if athanor != "" && e.Athanor != athanor {
			continue
		}
		if e.asked && e.ending && e.goes(now) && (e.Machine == nil || !l.Rests(e.Machine)) {
			bytes += l.yields(e, athanor == "", now)
		}
		if now.Sub(e.leftAt) < StaleAfter {
			bytes += e.left
		}
	}
	return bytes
}

// held is the account of the pool a refusal of e carries: each place of
// e's athanor by its charge, a session in a VM by its reading and the VM by
// what it holds beyond its sessions' readings (computerBytes), so the
// person's holdings of a VM together are its charge; everyone else's as
// one sum, their relays in it. What it needs and what is free have the relays
// in them too, as the pool has.
func (l *Ledger) held(e *Entry, in map[*Entry]bool, now time.Time) Held {
	h := Held{Need: l.need(e, in), Free: l.free(in, now), Mine: []Holding{}}
	for _, o := range l.admitted {
		if in[o] || o == e {
			continue
		}
		// Everyone else's is the sum of their own charges: nothing of e's
		// athanor's is taken from it, where a session's reading passes its
		// VM's charge and the VM's holding stops at 0.
		if e.Athanor == "" || o.Athanor != e.Athanor {
			h.Others += l.charge(o, now) + o.Relay
			continue
		}
		c := l.charge(o, now)
		switch {
		case o.vm:
			c = l.computerBytes(o, now)
		case o.Machine != nil:
			c = o.reading
		}
		holding := Holding{Kind: o.Kind, Bytes: c}
		if o.Role == e.Role && !o.vm {
			holding.Subject = o.Subject
		}
		h.Mine = append(h.Mine, holding)
	}
	return h
}
