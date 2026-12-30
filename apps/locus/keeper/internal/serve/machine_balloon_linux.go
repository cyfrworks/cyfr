// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"context"
	"fmt"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// What a quiet VM gives back. A person's VM keeps, between their messages,
// memory its guest has no use for and its host cannot take: kernel caches, and
// what a program freed and may take again at any moment. Once it is quiet
// (admission.Quiet) less is plugged in it, and then its balloon takes what the
// guest says is available, a step at a time, down to a margin its programs go
// on with. Before any work reaches it, it has everything again: the room is
// reserved in the ledger first (admission's Stir), the balloon gives all it
// holds back and is seen to be empty, what was unplugged is plugged, and only
// then does what waits go on (awaitWhole).
//
// The guest's word decides what is asked of it and nothing else: the pool has
// what a VM gave back once the VMM's group's reading shows it gone, and the
// group's own bound stands whatever the balloon does. A step is asked for by
// what the guest said of its memory since it has been the size it is, never
// twice by one word. A guest whose word is no longer new, or that is short of
// memory, is asked for nothing more and has everything back.
const (
	// balloonStepMiB is what the balloon grows by at each look, and
	// pressedSteps how many steps at once where the pool is pressed, for the
	// longest at rest of the VMs that still have something to give.
	balloonStepMiB = 64
	pressedSteps   = 4
	// shortMiB is how much more than its programs go on unslowed with
	// (vm.GuestFree) a guest has free when it is short: it has its memory back
	// before it slows them, since its own first process asks for none of what
	// its balloon holds. spareMiB is how much more than that a balloon leaves
	// free, past the 128 MiB that free memory falls by for a moment while the
	// guest reports pages, so that nothing is taken and given back in turn.
	// Together they are more than a session's start is allowed beside what a
	// guest keeps (admission.Allowance and GrowSpareBytes).
	shortMiB = 64
	spareMiB = 192
	// lookRest is the least time between two looks at a balloon: the guest
	// says something new once a second (vm.GuestMemory).
	lookRest = 500 * time.Millisecond
	// balloonPoll is how often a balloon that gives its memory back is read
	// until it holds none.
	balloonPoll = 2 * time.Millisecond
	// memoryRestoreWait covers a synchronous disk flush and the time for the
	// guest to take back its memory. Each VMM API request has its own bound.
	memoryRestoreWait = 20 * time.Second
)

// wholeWait bounds a VM's having everything back, its balloon empty and its
// memory plugged, which takes it milliseconds: past it the guest is in no
// known state, and the VM ends with nothing sent to it. A variable its tests
// shorten.
var wholeWait = memoryRestoreWait

// tended is a VM's memory as tendMemory last asked for it: its goroutine's
// alone.
type tended struct {
	s  *server
	m  *machine
	vm guestVM
	// plugged bounds what has been asked to be plugged, including requests
	// whose answers did not arrive. target is what the balloon is asked to hold.
	plugged, target int
	// plugUnconfirmed means the VMM may have applied a request whose answer
	// the keeper did not receive.
	plugUnconfirmed bool
	// has is what the balloon held and what was plugged at the last look,
	// and before what the guest had last said when a look first found that:
	// only what it says after is of the memory it has.
	has    sizes
	before vm.GuestMemory
	// lookedAt is when the balloon was last read; said is what the guest
	// said then, and saidAt when that was last new, zero before it was once.
	lookedAt, saidAt time.Time
	said             vm.GuestMemory
	// returning is since when the VM is being given everything back, zero
	// for not, asked that its balloon was told so, and emptied that it is
	// known to hold nothing.
	returning      time.Time
	asked, emptied bool
}

// sizes are what a VM's balloon holds and what is plugged in it.
type sizes struct {
	held    uint64
	plugged int
}

// look brings the VM's memory a step nearer to what its phase asks for, and
// answers whether it is to look again at once. An error is a VM whose memory
// is no longer followed.
func (t *tended) look() (again bool, err error) {
	s, m := t.s, t.m
	s.mu.Lock()
	phase := s.ledger.Phase(m.entry, now())
	if phase == admission.Quiet && m.whole == nil {
		m.whole, m.drained = make(chan struct{}), false
		s.ledger.Lend(m.entry, 0)
	}
	whole, plug, steps := m.whole == nil, m.plug(s.shows(m, phase)), s.stepsOf(m)
	ending := m.ending
	s.mu.Unlock()
	switch {
	case whole:
		return false, t.plug(context.Background(), plug)
	case !t.returning.IsZero() || phase == admission.Active:
		return t.giveBack(plug)
	case phase == admission.Quiet:
		return t.take(plug, steps)
	case ending || t.target == 0:
		return false, nil
	}
	// A start waits for room: the balloon takes nothing more and gives nothing
	// back for that, and is watched all the same.
	_, state := t.watch(t.plugged)
	return state == unwell, nil
}

// plug has mib plugged beside the boot's.
func (t *tended) plug(ctx context.Context, mib int) error {
	if mib == t.plugged && !t.plugUnconfirmed {
		return nil
	}
	if err := t.vm.Plug(ctx, mib); err != nil {
		t.plugged = max(t.plugged, mib)
		t.plugUnconfirmed = true
		return err
	}
	t.plugged, t.plugUnconfirmed = mib, false
	return nil
}

// stepsOf is how many steps m's balloon may take at one look; s.mu is held.
func (s *server) stepsOf(m *machine) int {
	at := now()
	if !s.ledger.Pressed(at) {
		return 1
	}
	for _, e := range s.ledger.LongestQuiet(at) {
		if first := e.Ref.(machineRef).m; !first.drained {
			if first == m {
				return pressedSteps
			}
			break
		}
	}
	return 1
}

// state is what a look at a VM something is taken of finds.
type state int

const (
	// unknown is a VM not looked at again yet, or whose guest has said nothing
	// of the memory it has: nothing is done by it.
	unknown state = iota
	// well is a guest that says, of the memory it has, that it can do with it.
	well
	// unwell is a guest short of memory, or whose word stood still past
	// admission.StaleAfter, with something in its balloon: its VM is stirred,
	// so it has all of it back and is left alone until it is quiet again.
	unwell
)

// watch looks at the VM's balloon, whose guest is to have plug plugged beside
// its boot's: how much more it may be asked to hold, and how the guest is.
func (t *tended) watch(plug int) (more int, _ state) {
	at := now()
	if !t.lookedAt.IsZero() && at.Sub(t.lookedAt) < lookRest {
		return 0, unknown
	}
	t.lookedAt = at
	s, m := t.s, t.m
	stir := func() (int, state) {
		s.mu.Lock()
		defer s.mu.Unlock()
		m.drained = true
		if t.target == 0 {
			return 0, unknown
		}
		s.ledger.Stir(m.entry, now())
		return 0, unwell
	}
	// A VMM that does not answer says nothing new.
	b, berr := t.vm.Balloon(context.Background())
	plugged, perr := t.vm.Plugged(context.Background())
	if berr != nil || perr != nil {
		if at.Sub(t.saidAt) >= admission.StaleAfter {
			return stir()
		}
		return 0, unknown
	}
	said, had := t.said, t.has
	if b.Guest.Told && b.Guest != said {
		if said.Told {
			t.saidAt = at
		}
		t.said = b.Guest
	}
	if t.has = (sizes{b.HeldBytes, plugged}); t.has != had {
		t.before = b.Guest
	}
	switch {
	case !said.Told:
		// What it says now is new only if the next differs.
		return 0, unknown
	case t.saidAt.IsZero(), at.Sub(t.saidAt) >= admission.StaleAfter:
		return stir()
	case b.Guest.OOMKills > said.OOMKills, b.HeldBytes < had.held:
		// The kernel ended a process there, or took pages of the balloon
		// back so as not to.
		return stir()
	}
	more, short := balloonRoom(b.Guest, max(plugged-plug, 0), t.target)
	switch {
	case short:
		return stir()
	case b.HeldBytes < uint64(t.target)<<20:
		// It has not yet got what it was last asked for, or finds no more.
		s.mu.Lock()
		m.drained = b.HeldBytes == had.held
		s.mu.Unlock()
		return 0, unknown
	case b.Guest == t.before:
		// Said before its memory was the size it is.
		return 0, unknown
	}
	return more, well
}

// take has the quiet VM give back a step more: first what is plugged beyond
// plug, then what its guest has available, steps at a time.
func (t *tended) take(plug, steps int) (again bool, err error) {
	if err := t.plug(context.Background(), plug); err != nil {
		return false, err
	}
	more, state := t.watch(plug)
	if state != well {
		return state == unwell, nil
	}
	s, m := t.s, t.m
	target := t.target + min(steps*balloonStepMiB, more)
	drained := target == t.target
	s.mu.Lock()
	m.drained = drained
	// Decided and said in one step: work that comes after it finds what was
	// asked for here to reserve, and waits until it is given back.
	quiet := s.ledger.Phase(m.entry, now()) == admission.Quiet
	if quiet && !drained {
		s.ledger.Lend(m.entry, uint64(target)<<20)
	}
	s.mu.Unlock()
	if !quiet || drained {
		return !quiet, nil
	}
	t.target = target
	if t.vm.Inflate(context.Background(), target) != nil {
		// Asked or not, it is asked back: a VMM that does not take that
		// either is no longer followed (giveBack).
		s.mu.Lock()
		s.ledger.Stir(m.entry, now())
		s.mu.Unlock()
		return true, nil
	}
	return false, nil
}

// balloonRoom is how much more a balloon asked for target MiB may be asked to
// hold, in whole steps, by its guest's word g, of whose memory leaving MiB are
// about to be unplugged; and whether the guest is short of memory as it is.
// What the guest has free is its programs' first, by the bound it slows them
// at itself (vm.GuestFree): it is short a little before that, and keeps more
// beside. The files they run from and read again are not asked for, nor what
// only its kernel's caches would make room for; nor does a guest go under what
// a VM and one session are allowed together.
func balloonRoom(g vm.GuestMemory, leaving, target int) (more int, short bool) {
	// The guest's numbers are its own: each is read as no more than all it
	// says it has, and that as no more than a VM may be.
	total := int(min(g.Total, maxGuestBytes) >> 20)
	in := func(bytes uint64) int { return int(min(bytes, g.Total, maxGuestBytes) >> 20) }
	free := min(in(g.Available)-in(g.Caches), in(g.Free)) - leaving
	has := max(total-leaving-target, 0)
	floor := int(vm.GuestFree(uint64(has)<<20)>>20) + shortMiB
	if free < floor {
		return 0, true
	}
	least := int((admission.MachineBytes + admission.Allowance(admission.Session)) >> 20)
	more = min(free-floor-spareMiB, has-least)
	return max(more, 0) / balloonStepMiB * balloonStepMiB, false
}

// maxGuestBytes is past any memory a guest may have, and far within an int.
const maxGuestBytes = 1 << 44

// giveBack gives the VM everything back, a look at a time: its balloon is
// asked for nothing and read until it holds nothing, then what is to be shown
// is plugged and read until it is there, and only then does what waits for the
// VM go on. One that has not all of it within wholeWait is no longer followed,
// though it be found whole just after: what waits was promised no later.
func (t *tended) giveBack(plug int) (again bool, err error) {
	s, m := t.s, t.m
	if t.returning.IsZero() {
		t.returning = time.Now()
		s.heldChanged()
	}
	deadline := t.returning.Add(wholeWait)
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	why := t.restore(ctx, plug)
	switch late := !time.Now().Before(deadline); {
	case late && why == nil:
		return false, fmt.Errorf("it had all its memory back only after %s", wholeWait)
	case late:
		return false, fmt.Errorf("it has not all its memory back within %s: %v", wholeWait, why)
	case why != nil:
		return true, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	*t = tended{s: s, m: m, vm: t.vm, plugged: t.plugged, lookedAt: t.lookedAt}
	s.ledger.Restored(m.entry, now())
	close(m.whole)
	m.whole = nil
	return true, nil
}

// restore goes on with giving the VM everything back, within ctx, and says what
// of it is not yet known to be there.
func (t *tended) restore(ctx context.Context, plug int) error {
	if t.target > 0 && !t.emptied {
		if !t.asked {
			if err := t.vm.Inflate(ctx, 0); err != nil {
				return err
			}
			t.asked = true
		}
		b, err := t.vm.Balloon(ctx)
		switch {
		case err != nil:
			return err
		case b.HeldBytes > 0:
			return fmt.Errorf("its balloon still holds %d bytes", b.HeldBytes)
		}
	}
	t.emptied = true
	if err := t.plug(ctx, plug); err != nil {
		return err
	}
	got, err := t.vm.Plugged(ctx)
	if err == nil && got < plug {
		err = fmt.Errorf("%d MiB of %d are plugged", got, plug)
	}
	return err
}

// awaitWhole says that work comes to m, and answers once m runs and has all its
// memory for it, or false once it has ended, or sleeps on for want of room, or
// once gone closes, nil where the wait is no role's. Whatever sends work into
// a VM calls it first, and sends nothing on false.
func (s *server) awaitWhole(m *machine, gone <-chan struct{}) bool {
	s.mu.Lock()
	s.ledger.Comes(m.entry, now())
	whole, refused := m.whole, m.refused
	s.mu.Unlock()
	if whole == nil {
		return true
	}
	m.wake()
	select {
	case <-whole:
		return true
	case <-refused:
		return false
	case <-m.gone:
		return false
	case <-gone:
		return false
	}
}
