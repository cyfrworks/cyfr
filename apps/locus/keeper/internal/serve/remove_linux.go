// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"errors"
	"fmt"
	"os"
	"sort"
	"time"

	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/home"
	"github.com/cyfr/locus/keeper/internal/packview"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/retire"
)

// A person's disk removed whole (protocol: disk_remove). The keeper alone
// removes a disk, and finds it by its own record. The removal is one
// procedure, removeDisk, which runs at the client's ask, at the release of
// a session or a VM of a person whose removal it could not finish, and at
// the keeper's start, and which every one of them may run again:
//
//  1. The disk's record is marked Removing, durably, under the disk's lock,
//     before anything of it is touched. From then on the keeper refuses a
//     session place of the person, a spawn claiming one, a kept spawn, a
//     home request and a scratch session's disk on that disk, and the
//     person's packs requests.
//  2. Each home's lock is taken and let go in turn, outside the disk's lock
//     (the documented order is a home's, then its disk's, then the uid's):
//     a start that found the disk before the mark holds its home's lock
//     until its spawn is held, so every such spawn is the keeper's now.
//  3. Every session of the person is retired, its group's end awaited; the
//     person's VMs are killed, their disk being removed next, and their
//     release awaited; then every session's own end. All within one bound,
//     the close's own (machineCloseWait): past it the removal answers
//     DiskRemoving and is finished when what held it ends.
//  4. retireDisk, under the disk's lock and its uid's: the folder or the
//     image with every process of the uid, the person's packs, and the
//     record last, after which the uid may be drawn for another disk.
//
// A keeper killed after the mark leaves a record its next start finds
// marked; the record is removed last, so nothing is ever left unrecorded.

// handleDiskRemove answers a disk_remove: `disk` with its state, or the
// code the removal is refused with.
func (s *server) handleDiskRemove(c *client, req *protocol.Request) {
	if s.keepsNoHomes(c, req) {
		return
	}
	state, code := s.removeDisk("disk_remove "+req.ID, req.Athanor)
	if code != "" {
		s.send(c, protocol.NewError(req.ID, "", code))
		return
	}
	s.send(c, protocol.NewDiskReply(req.ID, state))
}

// removing reports whether athanor's disk is being removed; s.mu is held.
func (s *server) removing(athanor string) bool {
	s.keptMaps()
	d := s.disks[athanor]
	return d != nil && d.Removing
}

// removeDisk removes athanor's disk whole, for what, and answers its state
// (protocol.DiskRemoved, DiskRemoving) or the code it is refused with. One
// removal of a person runs at a time.
func (s *server) removeDisk(what, athanor string) (string, string) {
	defer s.lockIn(&s.removals, athanor)()
	d, code := s.markRemoving(what, athanor)
	if code != "" {
		return "", code
	}
	if d == nil {
		return protocol.DiskRemoved, ""
	}
	s.stepped("marked")
	for _, id := range d.Homes {
		s.lockHome(id)()
	}
	if !s.endPersonsWork(athanor, d.UID, time.Now().Add(machineCloseWait)) {
		s.log.Warn("%s: the disk of uid %d is not removed yet: their work has not ended within %s; it is removed once it has", what, d.UID, machineCloseWait)
		return protocol.DiskRemoving, ""
	}
	s.stepped("ended")
	err := s.retireDisk(athanor)
	switch {
	case errors.Is(err, packview.ErrInUse):
		s.log.Warn("%s: the disk of uid %d is not removed yet: %v; it is removed once that has ended", what, d.UID, err)
		return protocol.DiskRemoving, ""
	case err != nil:
		s.log.Error("%s: the disk of uid %d is not removed: %v; its mark stays, and no session of the person starts", what, d.UID, err)
		return "", protocol.CodeInternal
	}
	s.log.Info("%s: the disk of uid %d is removed: its homes, its work folder or image, the person's packs, its record and its uid", what, d.UID)
	return protocol.DiskRemoved, ""
}

// markRemoving marks athanor's disk Removing under its lock, where it is
// not marked yet, and answers the disk as marked, nil where there is none.
// A mark that was not written refuses the removal; the index then holds
// what the record on disk says (putDisk).
func (s *server) markRemoving(what, athanor string) (*home.Disk, string) {
	defer s.lockDisk(athanor)()
	s.mu.Lock()
	s.keptMaps()
	var d *home.Disk
	if recorded := s.disks[athanor]; recorded != nil {
		copied := *recorded
		d = &copied
	}
	s.mu.Unlock()
	if d == nil || d.Removing {
		return d, ""
	}
	d.Removing = true
	if err := s.putDisk(*d); err != nil {
		s.log.Error("%s: marking the disk of uid %d as being removed: %v", what, d.UID, err)
		return nil, protocol.CodeInternal
	}
	return d, ""
}

// endPersonsWork ends everything of the person whose disk of uid is
// athanor's, by deadline, and answers whether it all ended in time: every
// session of theirs is retired as a release does and, on the host, its
// group's end awaited; then their VMs are killed, with every session in
// them, and their release awaited; then each session's own end, which lets
// go of its packs. Their sessions are the kept role's spawns of the
// athanor's places, those under the disk's uid and those in the person's
// VM.
func (s *server) endPersonsWork(athanor string, uid int, deadline time.Time) bool {
	s.mu.Lock()
	var sessions []*spawn
	for _, sp := range s.spawns {
		if s.personsSession(sp, athanor, uid) {
			sessions = append(sessions, sp)
		}
	}
	s.mu.Unlock()
	for _, sp := range sessions {
		s.retire(sp, homeRetireGrace, true)
	}
	// A session in a VM ends with its VM, killed next: only a session on
	// the host is waited for before.
	for _, sp := range sessions {
		if sp.groupEnded != nil && !until(sp.groupEnded, deadline) {
			return false
		}
	}
	if !s.endPersonsMachines(athanor, deadline) {
		return false
	}
	for _, sp := range sessions {
		if !until(sp.retired, deadline) {
			return false
		}
	}
	return true
}

// personsSession reports whether sp is a session of athanor's person, whose
// disk is of uid; s.mu is held.
func (s *server) personsSession(sp *spawn, athanor string, uid int) bool {
	switch {
	case sp.machine != nil:
		return sp.machine.athanor == athanor
	case sp.kept:
		return sp.account.UID == uid
	}
	p := sp.client.places[sp.place]
	return sp.client.role.spec.Kept && p != nil && p.whose.Athanor == athanor
}

// endPersonsMachines kills every VM of athanor's person that runs or boots,
// once, and waits by deadline until none is left unreleased: its group
// empty, its route withdrawn and its device let go (finishMachine). It
// answers whether that happened in time. A VM placed and never booted
// holds nothing of the disk, and boots no more (claimPlace).
func (s *server) endPersonsMachines(athanor string, deadline time.Time) bool {
	killed := map[*machine]bool{}
	for {
		s.mu.Lock()
		var standing []*machine
		for _, m := range s.machinesOf(athanor) {
			if m.vm != nil || m.booting {
				standing = append(standing, m)
			}
		}
		s.mu.Unlock()
		if len(standing) == 0 {
			return true
		}
		for _, m := range standing {
			s.mu.Lock()
			running := m.vm != nil
			s.mu.Unlock()
			if running && !killed[m] {
				killed[m] = true
				s.loseMachine(m, "its person's disk is being removed")
			}
		}
		left := time.Until(deadline)
		if left <= 0 {
			return false
		}
		// A boot's end and a release close no one channel a removal can
		// wait on together: it looks again, within its bound.
		time.Sleep(min(cgroup.PollInterval, left))
	}
}

// machinesOf is every VM of athanor's not yet released: the one its places
// name, the one that follows, and every one that ended and is not yet
// released; s.mu is held.
func (s *server) machinesOf(athanor string) []*machine {
	var out []*machine
	seen := map[*machine]bool{}
	add := func(m *machine) {
		if m == nil || seen[m] {
			return
		}
		seen[m] = true
		select {
		case <-m.done:
		default:
			out = append(out, m)
		}
	}
	if m := s.vms[athanor]; m != nil {
		add(m)
		add(m.prev)
	}
	for m := range s.vmsEnding {
		if m.athanor == athanor {
			add(m)
		}
	}
	return out
}

// until waits for done by deadline, and answers whether it closed.
func until(done <-chan struct{}, deadline time.Time) bool {
	select {
	case <-done:
		return true
	default:
	}
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	select {
	case <-done:
		return true
	case <-timer.C:
		return false
	}
}

// retireDisk retires athanor's disk whole, of either form, under the disk's
// lock and its uid's: its folder or its image and every process of the uid,
// as the uid (`cyfr-locus retire`), then the keeper's copy of the person's
// packs, then its record, which frees the uid for another disk. A disk with
// no record is gone already. It is the one retirement of a whole disk: a
// removal's (removeDisk) and a start's that gives the wall to a directory
// disk (retireDirectories). A step that fails leaves the rest, the record
// among them, for the next retirement.
func (s *server) retireDisk(athanor string) error {
	defer s.lockDisk(athanor)()
	s.mu.Lock()
	s.keptMaps()
	d := s.disks[athanor]
	s.mu.Unlock()
	if d == nil {
		return nil
	}
	path := s.cfg.Kept.DiskPath(athanor)
	if d.Form == home.FormImage {
		path = s.cfg.Kept.ImagePath(athanor)
	}
	lock := s.keptLock(d.UID)
	lock.Lock()
	defer lock.Unlock()
	if exit := s.runRetire(KeptAccount(d.UID), []string{path}, 0); exit != retire.ExitClean && exit != retire.ExitResidue {
		return fmt.Errorf("retiring uid %d exited %d", d.UID, exit)
	}
	if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
		return fmt.Errorf("%s is still there after its retirement (%v)", path, err)
	}
	s.stepped("retired")
	if s.packs != nil {
		if err := s.packs.Remove(athanor); err != nil {
			return fmt.Errorf("the person's packs: %w", err)
		}
	}
	s.stepped("packs")
	if err := s.cfg.Kept.RemoveDisk(athanor); err != nil {
		return fmt.Errorf("its record: %w", err)
	}
	s.indexDisk(athanor, nil)
	return nil
}

// stepped tells a test's removalStep that a removal passed step.
func (s *server) stepped(step string) {
	if s.removalStep != nil {
		s.removalStep(step)
	}
}

// finishRemovals finishes, at the keeper's start and before any role
// (giveWall), every removal a keeper killed part way left: nothing of
// anyone runs yet.
func (s *server) finishRemovals() {
	if s.cfg.Kept == nil {
		return
	}
	s.mu.Lock()
	s.keptMaps()
	var marked []string
	for a, d := range s.disks {
		if d.Removing {
			marked = append(marked, a)
		}
	}
	s.mu.Unlock()
	sort.Strings(marked)
	for _, a := range marked {
		if state, code := s.removeDisk("the keeper's start", a); state != protocol.DiskRemoved {
			s.log.Error("a disk marked as being removed is not removed at the keeper's start (%s): its person's sessions are refused", code)
		}
	}
}
