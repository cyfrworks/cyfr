// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"errors"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/vm"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// Everything here is some home's: a person is known by their home's id before
// their own (locushomes.In), and what is asked for a home that has no file here
// is refused, whatever it is. What a home runs lasts no longer than the home is
// known here. The role homes make their streams to sees to it itself: it closes a
// home's stream before it ends its runs, so that nobody is told of them
// (runtime.Homes). A builds or a programs role, whose sessions' leases the home
// renews, is held to it here.
//
// A home that is known no more may only be closed, and be known again by another
// secret: what it keeps here, its folder, its records and what the keeper knows
// of them, stays as it is, and only what it runs ends. It has left once its folder
// is gone too, which whoever takes a home away removes when nothing of it runs
// here any more: its disks are then known no more, and their uids are anybody's
// (forgetGone). Only an ask of the home's begins a disk's removal, and one that
// has begun is finished whether or not the home is known by then, by whatever it
// waits for or by the keeper's next start (finishRemoval): it needs nothing of the
// home's, and no disk is left half removed.

// homesEvery is how often the file of each home that has work here is read
// again: with the time its work takes to end, nothing of a home whose file is
// gone is left within 5 seconds.
var homesEvery = 2 * time.Second

// unknownEndWait bounds the end of a person's VM whose home is known here no
// more, from when that is seen until its VMM is killed, whatever its guest says:
// beside homesEvery, it is over within the same 5 seconds.
const unknownEndWait = 2500 * time.Millisecond

// unknownReleaseWait is how much of that its guest has to release the sessions
// in it, before it is asked to end with them.
const unknownReleaseWait = time.Second

// homeKnownFor is how long what a home's file last said is good for while the
// file cannot be read, for a reason that is not the file's own.
const homeKnownFor = 15 * time.Second

// homesRead is what each home's file last said, and when, and what the log was
// last told of why it did not read.
type homesRead struct {
	mu   sync.Mutex
	last map[string]homeRead
	told map[string]string
}

type homeRead struct {
	key macenvelope.Key
	at  time.Time
}

func (r *homesRead) lock() {
	r.mu.Lock()
	if r.last == nil {
		r.last, r.told = map[string]homeRead{}, map[string]string{}
	}
}

// servesHomes is whether the keeper runs for homes, which have their files here.
// One that does not is asked by whoever holds its roles' ports, and what it is
// asked for is no home's.
func (s *server) servesHomes() bool { return s.locus.Name != "" }

// homeOf is the home that athanor is of, "" for one that names none.
func homeOf(athanor string) string {
	home, _ := locushomes.Of(athanor)
	return home
}

// knownAs is the secret home is known by here now, and the zero Key and false for
// one that is not known. Where this machine cannot read its file, for a reason
// that is not the file's own, what it last said is good for homeKnownFor.
func (s *server) knownAs(home string) (key macenvelope.Key, known bool) {
	key, err := s.cfg.Locus.Home(home)
	r := &s.homes
	r.lock()
	defer r.mu.Unlock()
	switch last, read := r.last[home]; {
	case err == nil:
		r.last[home] = homeRead{key, now()}
		delete(r.told, home)
		return key, true
	case errors.Is(err, locushomes.ErrUnknownHome):
		delete(r.last, home)
		delete(r.told, home)
		return key, false
	default:
		s.tells(home, err)
		if errors.Is(err, locushomes.ErrUnread) || !read || now().Sub(last.at) >= homeKnownFor {
			delete(r.last, home)
			return key, false
		}
		return last.key, true
	}
}

// tells the log why the file of home did not read, once for as long as that is
// why; s.homes.mu is held.
func (s *server) tells(home string, err error) {
	if why := err.Error(); s.homes.told[home] != why {
		s.homes.told[home] = why
		s.log.Error("the file of the home %s: %v", home, err)
	}
}

// admits is what athanor's home is known by here now, for what is made for it,
// and false where it is not known, or none is named. A keeper that runs for no
// home lets everyone in.
func (s *server) admits(athanor string) (macenvelope.Key, bool) {
	if !s.servesHomes() {
		return macenvelope.Key{}, true
	}
	return s.knownAs(homeOf(athanor))
}

// admitsPlace is admits for a place of c's, which of the role that keeps the
// floor may be nobody's yet.
func (s *server) admitsPlace(c *client, athanor string) (macenvelope.Key, bool) {
	if athanor == "" && c.role.spec.Floor {
		return macenvelope.Key{}, true
	}
	s.forgetGone(homeOf(athanor))
	return s.admits(athanor)
}

// isKnownBy is whether the home something was made for, which was known by made
// then, is known still: by here now, the zero Key where it is not.
func (s *server) isKnownBy(made, here macenvelope.Key) bool {
	return !s.servesHomes() || made.Equal(here)
}

// asksFor is the home req is for, "" for one that names none, and whether it is
// looked at before anything is done for it (handle). A place and an assign are
// looked at as they are made (admitsPlace), and a spawn by its place (claimPlace);
// what else names a place, or a spawn, is of the home that one was made for.
func asksFor(req *protocol.Request) (home string, before bool) {
	switch req.Type {
	case protocol.TypeHomeList, protocol.TypeReport:
		return req.HomeID, true
	case protocol.TypeHomeMake, protocol.TypeHomeMeasure, protocol.TypeHomeReset, protocol.TypeHomeRetire,
		protocol.TypeDiskRemove, protocol.TypePacksHold, protocol.TypePacksPut:
		return homeOf(req.Athanor), true
	}
	return homeOf(req.Athanor), false
}

// ofUnknown is whether req is for a home that is not known here, or for none
// where the keeper runs for homes, and is looked at for that before it is handled.
func (s *server) ofUnknown(req *protocol.Request) bool {
	home, before := asksFor(req)
	if !before || !s.servesHomes() {
		return false
	}
	s.forgetGone(home)
	_, known := s.knownAs(home)
	return !known
}

// unadmitted refuses what req asks for a home that is not known here, and ends
// whatever the home still has here, which need not wait to be looked for.
func (s *server) unadmitted(c *client, req *protocol.Request) {
	s.log.Warn("%s %s of role %s refused: no such home is known here", req.Type, req.ID, c.role.spec.Name)
	home, _ := asksFor(req)
	s.endWork(home, s.homesWork()[home])
	s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnknownHome))
}

// watchHomes ends the work of homes that are known here no more, until stop
// closes.
func (s *server) watchHomes(stop <-chan struct{}) {
	tick := time.NewTicker(homesEvery)
	defer tick.Stop()
	for {
		select {
		case <-stop:
			return
		case <-tick.C:
			s.endUnknown()
			s.forgetHomesGone()
		}
	}
}

// forgetHomesGone forgets each home that has left (forgetGone).
func (s *server) forgetHomesGone() {
	homes := map[string]bool{}
	s.mu.Lock()
	for athanor := range s.disks {
		homes[homeOf(athanor)] = true
	}
	for home := range s.refusedHomes {
		homes[home] = true
	}
	s.mu.Unlock()
	for home := range homes {
		s.forgetGone(home)
	}
}

// forgetGone has the disks of home leave the index where its folder is gone and
// nothing of the home is left here that could use one: no place, no VM and no
// change of a disk under way. Their uids are then drawn again, and a home that
// comes back begins as one that never was here. It is asked at each look at the
// homes, and before anything is done for one, which may have left and come back
// since the last.
func (s *server) forgetGone(home string) {
	if s.cfg.Kept == nil || !s.cfg.Kept.Gone(home) {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.uses(home) {
		return
	}
	delete(s.refusedHomes, home)
	gone := 0
	for athanor := range s.disks {
		if homeOf(athanor) == home {
			s.indexLocked(athanor, nil)
			gone++
		}
	}
	if gone > 0 {
		s.log.Info("the folder of the home %s is gone: its %d disks are known no more, and their uids are free", home, gone)
	}
}

// uses is whether anything of home is left here that has or changes a disk of
// its: a place, a VM, a start or a session of a role's process that ended, a
// change of a record (lockDisk), of a kept home (lockHome) or a removal under way,
// each from its first step to its last; s.mu is held.
func (s *server) uses(home string) bool {
	for _, r := range s.roles {
		if r.client == nil {
			continue
		}
		for _, p := range r.client.places {
			if homeOf(p.whose.Athanor) == home {
				return true
			}
		}
	}
	for athanor := range s.vms {
		if homeOf(athanor) == home {
			return true
		}
	}
	for m := range s.vmsEnding {
		if homeOf(m.athanor) == home {
			return true
		}
	}
	for athanor := range s.named {
		if homeOf(athanor) == home {
			return true
		}
	}
	for _, under := range []map[string]*homeLock{s.diskOps, s.homeOps, s.removals} {
		for of := range under {
			if homeOf(of) == home {
				return true
			}
		}
	}
	return false
}

// endUnknown ends, with no grace, every spawn whose home is known here no more,
// or by another secret than when its place was made, of each role but the one
// that homes make their streams to, and has no place of its that waits for a
// spawn be named by one. A person's VM that was made for such a home ends with
// them (endUnknownMachine). A spawn that is still being made is its start's, which
// finds its place so and is refused (hold).
func (s *server) endUnknown() {
	if !s.servesHomes() {
		return
	}
	for home, work := range s.homesWork() {
		s.endWork(home, work)
	}
}

// homeWork is what a home has here for as long as it is known: the places of
// its people, and their VMs.
type homeWork struct {
	places   []*place
	machines []*machine
}

// homesWork is what each home that has any has here.
func (s *server) homesWork() map[string]*homeWork {
	all := map[string]*homeWork{}
	of := func(athanor string) *homeWork {
		home := homeOf(athanor)
		if all[home] == nil {
			all[home] = &homeWork{}
		}
		return all[home]
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, r := range s.roles {
		if r.client == nil || r.spec.Homes {
			continue
		}
		for _, p := range r.client.places {
			if p.whose.Athanor != "" {
				w := of(p.whose.Athanor)
				w.places = append(w.places, p)
			}
		}
	}
	for athanor, m := range s.vms {
		w := of(athanor)
		w.machines = append(w.machines, m)
	}
	return all
}

// endWork ends all of work, home's, nil for none, that was made for the home as
// it is known here no more (endUnknown).
func (s *server) endWork(home string, work *homeWork) {
	if work == nil {
		return
	}
	here, _ := s.knownAs(home)
	var ended []*spawn
	s.mu.Lock()
	for _, p := range work.places {
		if s.isKnownBy(p.known, here) {
			continue
		}
		p.unknown = true
		if p.spawn != nil && s.spawns[p.spawn.id] == p.spawn {
			ended = append(ended, p.spawn)
		}
	}
	for _, m := range work.machines {
		s.endIfUnknown(m, here)
	}
	s.mu.Unlock()
	if len(ended) > 0 {
		s.log.Warn("the home %s is known here no more, or by another secret: %d of its spawns end", home, len(ended))
	}
	for _, sp := range ended {
		s.retire(sp, 0, true)
	}
}

// unknownHome is why a VM ends that was made for a home that is known here no
// more, or by another secret.
const unknownHome = "the home it was made for is known here no more, or by another secret"

// endIfUnknown ends m (endUnknownMachine), where its end has not begun, unless
// the home it was made for is known still, which is known by here now (admits).
// s.mu is held.
func (s *server) endIfUnknown(m *machine, here macenvelope.Key) {
	if !m.ending && !s.isKnownBy(m.known, here) {
		s.endUnknownMachine(m)
	}
}

// endUnknownMachine ends m, made for a home that is known here no more, whatever
// is in it or holds it: nothing joins it, wakes it or has it sleep from here on.
// One asleep, or on its way there or back, is gone at once and its checkpoint
// with it: none of its programs runs, and its disk was whole before it was saved.
// One that runs has its sessions released with no grace, and is then asked to
// end, so that its person's disk is whole too; a guest that does neither in
// unknownEndWait is killed. One that boots is ended by its boot (bootMachine).
// s.mu is held.
func (s *server) endUnknownMachine(m *machine) {
	m.ending, m.asked = true, unknownHome
	m.wake()
	g := m.vm
	if g == nil {
		return
	}
	s.log.Warn("a person's VM ends: %s", unknownHome)
	if m.checkpoint != nil || m.handing != nil {
		go g.Kill()
		return
	}
	var sessions []*spawn
	for _, sp := range s.spawns {
		if sp.machine == m {
			sessions = append(sessions, sp)
		}
	}
	began := time.Now()
	go func() {
		for _, sp := range sessions {
			s.retire(sp, 0, true)
		}
		// Its guest's word that nothing of a session is left is enough: what it
		// wrote last is read in its role's time, which is not waited for.
		for _, sp := range sessions {
			until(sp.guestEnded, began.Add(unknownReleaseWait))
		}
		if how := g.End(time.Until(began.Add(unknownEndWait))); how != vm.EndAcknowledged {
			s.log.Warn("a person's VM's end was not acknowledged within %s: %s", unknownEndWait, how)
		}
	}()
}
