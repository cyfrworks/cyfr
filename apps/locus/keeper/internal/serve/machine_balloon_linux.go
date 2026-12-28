// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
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
// group's own bound stands whatever the balloon does. A guest whose word is no
// longer new, or that is short of memory, is asked for nothing more and has
// everything back.
const (
	// balloonStepMiB is what the balloon grows by at each look, and
	// pressedSteps how many steps at once where the pool is pressed, for the
	// longest at rest of the VMs that still have something to give.
	balloonStepMiB = 64
	pressedSteps   = 4
	// guestReserveMiB is what a guest keeps outside its programs' group
	// (cmd/cyfr-guest's guestReserve).
	guestReserveMiB = 64
	// lookRest is the least time between two looks at a balloon: the guest
	// says something new once a second (vm.GuestMemory).
	lookRest = 500 * time.Millisecond
	// balloonPoll is how often a balloon that gives its memory back is read
	// until it holds none.
	balloonPoll = 2 * time.Millisecond
)

// growthMiB is what stays available to a quiet VM beside its reserve and its
// files: what a session's start is allowed, and a step of growth.
var growthMiB = int((admission.Allowance(admission.Session) + admission.GrowSpareBytes) >> 20)

// balloonWait bounds a balloon's giving back all it holds, which takes it
// milliseconds: past it the guest is in no known state, and the VM ends. A
// variable its tests shorten.
var balloonWait = 10 * time.Second

// tended is a VM's memory as tendMemory last asked for it: its goroutine's
// alone.
type tended struct {
	s *server
	m *machine
	// plugged and target are what is asked to be plugged and what the
	// balloon is asked to hold, in MiB; held is what it held at the last
	// look.
	plugged, target int
	held            uint64
	// lookedAt is when the balloon was last read; said is what the guest
	// said then, and saidAt when that was last new, zero before it was once.
	lookedAt, saidAt time.Time
	said             vm.GuestMemory
	// returning is since when the VM is being given everything back, asked
	// that its balloon was told so, and emptied since when that is known to
	// hold nothing; zero for not.
	returning, emptied time.Time
	asked              bool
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
	}
	whole, plug, steps := m.whole == nil, m.plug(s.shows(m, phase)), s.stepsOf(m)
	s.mu.Unlock()
	switch {
	case whole:
		return false, t.plug(plug)
	case !t.returning.IsZero() || phase == admission.Active:
		return t.giveBack(plug)
	case phase == admission.Quiet:
		return t.take(plug, steps)
	}
	return false, nil
}

// plug has mib plugged beside the boot's.
func (t *tended) plug(mib int) error {
	if mib == t.plugged {
		return nil
	}
	if err := t.m.vm.Plug(mib); err != nil {
		return err
	}
	t.plugged = mib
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

// take has the quiet VM give back a step more: first what is plugged beyond
// plug, then what its guest has available, steps at a time. A guest whose
// word stood still past admission.StaleAfter, or that is short, is stirred
// where its balloon holds anything, so it has all of it back and is left alone
// until it is quiet again.
func (t *tended) take(plug, steps int) (again bool, err error) {
	if err := t.plug(plug); err != nil {
		return false, err
	}
	at := now()
	if !t.lookedAt.IsZero() && at.Sub(t.lookedAt) < lookRest {
		return false, nil
	}
	t.lookedAt = at
	s, m := t.s, t.m
	stir := func() (bool, error) {
		s.mu.Lock()
		defer s.mu.Unlock()
		m.drained = true
		if t.target > 0 {
			s.ledger.Stir(m.entry, now())
		}
		return t.target > 0, nil
	}
	// A VMM that does not answer says nothing new.
	b, berr := m.vm.Balloon()
	plugged, perr := m.vm.Plugged()
	if berr != nil || perr != nil {
		if at.Sub(t.saidAt) >= admission.StaleAfter {
			return stir()
		}
		return false, nil
	}
	said, held := t.said, t.held
	if b.Guest.Told && b.Guest != said {
		if said.Told {
			t.saidAt = at
		}
		t.said = b.Guest
	}
	t.held = b.HeldBytes
	switch {
	case !said.Told:
		// What it says now is new only if the next differs.
		return false, nil
	case t.saidAt.IsZero(), at.Sub(t.saidAt) >= admission.StaleAfter:
		return stir()
	case said.Told && b.Guest.OOMKills > said.OOMKills, b.HeldBytes < held:
		// The kernel ended a process there, or took pages of the balloon
		// back so as not to.
		return stir()
	}
	more, short := balloonRoom(b.Guest, max(plugged-plug, 0), t.target)
	if short {
		return stir()
	}
	if b.HeldBytes < uint64(t.target)<<20 {
		// It has not yet got what it was last asked for, or finds no more.
		s.mu.Lock()
		m.drained = b.HeldBytes == held
		s.mu.Unlock()
		return false, nil
	}
	target := t.target + min(steps*balloonStepMiB, more)
	s.mu.Lock()
	m.drained = target == t.target
	// Decided and said in one step: work that comes after it finds what was
	// asked for here to reserve, and waits until it is given back.
	quiet := s.ledger.Phase(m.entry, now()) == admission.Quiet
	if quiet && !m.drained {
		s.ledger.Lend(m.entry, uint64(target)<<20)
	}
	s.mu.Unlock()
	if !quiet || m.drained {
		return !quiet, nil
	}
	t.target = target
	if m.vm.Inflate(target) != nil {
		// Asked or not, it is asked back: a VMM that does not take that
		// either is no longer followed (giveBack).
		return stir()
	}
	return false, nil
}

// balloonRoom is how much more a balloon asked for target MiB may be asked to
// hold, in whole steps, by its guest's word g, of whose memory leaving MiB are
// about to be unplugged; and whether the guest is short of memory as it is.
// What the guest has available is its programs' first: its reserve, the files
// they run from and read again, and what a start or a step of growth takes
// (growthMiB) are not asked for; nor does a guest go under what a VM and one
// session are allowed together.
func balloonRoom(g vm.GuestMemory, leaving, target int) (more int, short bool) {
	// The guest's numbers are its own: each is read as no more than all it
	// says it has, and that as no more than a VM may be.
	total := int(min(g.Total, maxGuestBytes) >> 20)
	in := func(bytes uint64) int { return int(min(bytes, g.Total, maxGuestBytes) >> 20) }
	spare := in(g.Available) - leaving - guestReserveMiB - in(g.Caches)
	if spare < int(admission.GrowSpareBytes>>20) {
		return 0, true
	}
	least := int((admission.MachineBytes + admission.Allowance(admission.Session)) >> 20)
	more = min(spare-growthMiB, total-leaving-target-least)
	return max(more, 0) / balloonStepMiB * balloonStepMiB, false
}

// maxGuestBytes is past any memory a guest may have, and far within an int.
const maxGuestBytes = 1 << 44

// giveBack gives the VM everything back, a look at a time: its balloon is
// asked for nothing and read until it holds nothing, then what is to be shown
// is plugged, for at most shownWait, and what waits for the VM goes on.
func (t *tended) giveBack(plug int) (again bool, err error) {
	s, m := t.s, t.m
	if t.returning.IsZero() {
		t.returning = time.Now()
		s.heldChanged()
	}
	if t.emptied.IsZero() {
		if t.target > 0 {
			if err := t.empty(); err != nil {
				if time.Since(t.returning) >= balloonWait {
					return false, fmt.Errorf("its balloon was not empty within %s: %w", balloonWait, err)
				}
				return true, nil
			}
		}
		t.target, t.held, t.emptied = 0, 0, time.Now()
	}
	if err := t.plug(plug); err != nil {
		return false, err
	}
	if got, err := m.vm.Plugged(); err == nil && got < plug && time.Since(t.emptied) < shownWait {
		return true, nil
	}
	t.returning, t.emptied, t.asked = time.Time{}, time.Time{}, false
	t.said, t.saidAt = vm.GuestMemory{}, time.Time{}
	s.mu.Lock()
	s.ledger.Lend(m.entry, 0)
	close(m.whole)
	m.whole = nil
	s.mu.Unlock()
	return true, nil
}

// empty asks the VM's balloon for nothing, once, and says why it is not yet
// known to hold nothing.
func (t *tended) empty() error {
	if !t.asked {
		if err := t.m.vm.Inflate(0); err != nil {
			return err
		}
		t.asked = true
	}
	b, err := t.m.vm.Balloon()
	if err == nil && b.HeldBytes > 0 {
		err = fmt.Errorf("it holds %d MiB", b.HeldBytes>>20)
	}
	return err
}

// awaitWhole says that work comes to m, and answers once m has all its memory
// for it, or false once it has ended. Whatever sends work into a VM calls it
// first, and sends nothing on false.
func (s *server) awaitWhole(m *machine) bool {
	s.mu.Lock()
	s.ledger.Stir(m.entry, now())
	whole, g := m.whole, m.vm
	s.mu.Unlock()
	if whole == nil {
		return true
	}
	m.wake()
	select {
	case <-whole:
		return true
	case <-g.Done():
		return false
	}
}
