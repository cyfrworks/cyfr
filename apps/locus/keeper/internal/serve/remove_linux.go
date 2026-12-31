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
// removes a disk, and finds it by its own record. Only the client's ask
// begins a removal (removeDisk), which marks the record; everything that
// can hold a removal up finishes one still marked when it ends
// (finishRemoval), and never marks one. The steps, each of which a later
// run takes again:
//
//  1. The record is marked Removing, durably, under the disk's lock,
//     before anything of it is touched; a person with no disk gets a
//     record of no disk for it (home.FormNone). The index, taking the
//     marked record, closes the person's packs in that step (indexLocked).
//  2. Each home's lock is taken and let go in turn, outside the disk's lock
//     (the documented order is a home's, then its disk's, then the uid's):
//     a home request, or a kept start, that found the disk before the mark
//     holds its home's lock until it is done, so every such one has ended
//     or is the keeper's now. This wait has no bound of its own: a kept
//     start booting the person's VM under its home's lock holds it for as
//     long as the boot.
//  3. The person's work ends, within one bound, the close's own
//     (machineCloseWait): every session of theirs is retired as a release
//     does, and on the host its group's end awaited; their VMs that run are
//     killed, their disk being removed next; and the removal waits until no
//     VM of theirs is unreleased and no place of theirs is named. Past the
//     bound it answers DiskRemoving, and what held it finishes it as it
//     ends.
//  4. retireDisk, under the disk's lock and its uid's: the folder or the
//     image with every process of the uid, as the uid, the person's packs,
//     and the record last; its leaving the index opens the person's packs
//     again, and the uid may be drawn for another disk.
//
// Every start of a person is seen by step 3 from its claim of its place,
// which reads the mark under s.mu, the lock the removal looks under: a
// named place of theirs is a start in flight or a session (s.named). A
// start claimed before the mark reads it again where what it made would
// become the person's (hold, and where a VM is set in bootMachine), and
// found marked there ends what it made and is refused unavailable; its
// place's freeing asks the finish (freePlace). So nothing of the person
// is left that the removal neither ends nor waits for, and nothing starts
// once it is marked. A home request takes its home's lock (step 2), and a
// packs request the store's (step 1), where the mark is read.
//
// A keeper killed after the mark leaves a record its next start finds
// marked and finishes (finishRemovals), beside the roles' own start: the
// person's sessions are refused until then. The record is removed last, so
// nothing is ever left unrecorded. A VM whose end could not clear what it
// held (machine.left) is not released until the keeper starts again: its
// person's image, marked record, packs, uid and the VM's charge stay until
// then, and every ask waits the bound again.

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

// personOf is the athanor whose session sp is, the athanor of its place
// when its role keeps homes, "" for any other; s.mu is held.
func (s *server) personOf(sp *spawn) string {
	if !sp.client.role.spec.Kept {
		return ""
	}
	if p := sp.client.places[sp.place]; p != nil {
		return p.whose.Athanor
	}
	return ""
}

// removeDisk is the client's ask: it marks athanor's disk (markRemoving)
// and removes it (removeMarked), answering its state (protocol.DiskRemoved,
// DiskRemoving) or the code it is refused with. One removal of a person
// runs at a time.
func (s *server) removeDisk(what, athanor string) (string, string) {
	defer s.lockIn(&s.removals, athanor)()
	d, code := s.markRemoving(what, athanor)
	if code != "" {
		return "", code
	}
	return s.removeMarked(what, d)
}

// finishRemoval finishes athanor's removal where its record is still
// marked, and answers as removeDisk does, "" where none is marked: it
// writes no mark, so a late call after the removal finished, the person
// since given a fresh disk, leaves that disk as it is. It is asked by what
// can hold a removal up as it ends: a named place freed (freePlace), which
// a start's end and a session's release both come to, a VM released or a
// place gone (settleDisk), and the keeper's start (finishRemovals). A boot
// the removal waits on past its bound is a session start's, whose place's
// freeing asks; one for a folder's operation runs under its home's lock,
// which the removal waits for before its bound begins.
func (s *server) finishRemoval(what, athanor string) (string, string) {
	defer s.lockIn(&s.removals, athanor)()
	s.mu.Lock()
	s.keptMaps()
	var d home.Disk
	marked := s.disks[athanor] != nil && s.disks[athanor].Removing
	if marked {
		d = *s.disks[athanor]
	}
	s.mu.Unlock()
	if !marked {
		return "", ""
	}
	return s.removeMarked(what, d)
}

// removeMarked takes the marked disk d's removal through its steps, with
// athanor's removal lock held.
func (s *server) removeMarked(what string, d home.Disk) (string, string) {
	s.stepped("marked")
	for _, id := range d.Homes {
		s.lockHome(d.Athanor, id)()
	}
	if !s.endPersonsWork(d.Athanor, time.Now().Add(machineCloseWait)) {
		s.log.Warn("%s: %s is not removed yet: the person's work has not ended within %s; it is removed once it has", what, describeDisk(d), machineCloseWait)
		return protocol.DiskRemoving, ""
	}
	s.stepped("ended")
	err := s.retireDisk(d.Athanor, true)
	switch {
	case errors.Is(err, packview.ErrInUse):
		s.log.Warn("%s: %s is not removed yet: %v; it is removed once that has ended", what, describeDisk(d), err)
		return protocol.DiskRemoving, ""
	case err != nil:
		s.log.Error("%s: %s is not removed: %v; its mark stays, and no session of the person starts", what, describeDisk(d), err)
		return "", protocol.CodeInternal
	}
	s.log.Info("%s: %s is removed: its homes, its work folder or image, the person's packs and its record", what, describeDisk(d))
	return protocol.DiskRemoved, ""
}

// describeDisk names d in the log.
func describeDisk(d home.Disk) string {
	if d.Form == home.FormNone {
		return "the record of a person with no disk"
	}
	return fmt.Sprintf("the disk of uid %d", d.UID)
}

// markRemoving marks athanor's disk Removing under its lock, where it is
// not marked yet, and answers the disk as marked: a person with no disk
// gets a record of no disk, marked (home.NoDisk). A mark that was not
// written refuses the removal; the index then holds what the record on
// disk says (putDisk).
func (s *server) markRemoving(what, athanor string) (home.Disk, string) {
	defer s.lockDisk(athanor)()
	s.mu.Lock()
	s.keptMaps()
	d := home.NoDisk(athanor)
	if recorded := s.disks[athanor]; recorded != nil {
		d = *recorded
		if d.Removing {
			s.mu.Unlock()
			return d, ""
		}
	}
	s.mu.Unlock()
	d.Removing, d.Resumable = true, false
	if err := s.putDisk(d); err != nil {
		s.log.Error("%s: marking %s as being removed: %v", what, describeDisk(d), err)
		return home.Disk{}, protocol.CodeInternal
	}
	return d, ""
}

// endPersonsWork ends everything of athanor's person by deadline, and
// answers whether it all ended in time: every session of theirs is retired
// as a release does and, on the host, its group's end awaited; then the
// removal waits until nothing of theirs stands (endPersonsStanding).
func (s *server) endPersonsWork(athanor string, deadline time.Time) bool {
	s.mu.Lock()
	var sessions []*spawn
	for _, sp := range s.spawns {
		if s.personOf(sp) == athanor {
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
	return s.endPersonsStanding(athanor, deadline)
}

// endPersonsStanding kills every VM of athanor's person that runs and has
// not begun its end, once,
// and waits by deadline until none of theirs is left unreleased (its group
// empty, its route withdrawn and its device let go: finishMachine) or
// booting, and no place of theirs is named (s.named): every session of
// theirs released, and every start claimed before the mark ended, having
// found it at its second reading. It answers whether that happened in
// time. A VM placed and never booted holds nothing of the disk, and boots
// no more (bootMachine).
func (s *server) endPersonsStanding(athanor string, deadline time.Time) bool {
	killed := map[*machine]bool{}
	for waited := false; ; waited = true {
		s.mu.Lock()
		var running []*machine
		standing := s.named[athanor] > 0
		for _, m := range s.machinesOf(athanor) {
			if m.vm != nil || m.booting {
				standing = true
			}
			if m.vm != nil && !m.ending && !killed[m] {
				killed[m] = true
				running = append(running, m)
			}
		}
		s.mu.Unlock()
		if !standing {
			return true
		}
		for _, m := range running {
			s.loseMachine(m, "its person's disk is being removed")
		}
		if !waited {
			s.stepped("standing")
		}
		left := time.Until(deadline)
		if left <= 0 {
			return false
		}
		// A boot's end, a release and a start's end close no one channel a
		// removal can wait on together: it looks again, within its bound.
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

// retireDisk retires athanor's disk whole, of any form, under the disk's
// lock and, for a disk, its uid's: its folder or its image and every
// process of the uid, as the uid (`cyfr-locus retire`); a record of no disk
// has neither, and nothing runs as uid 0 for it. Then the keeper's copy of
// the person's packs, then its record, which frees the uid for another
// disk and, leaving the index, opens the person's packs. A person with no record is
// retired already. It is the one retirement of a whole disk: a removal's
// (removeMarked), which is of a marked one, and a start's that gives the wall to a
// directory disk (retireDirectories). A disk that is not marked is no removal's,
// whatever it began with: the one it marked is gone, and this is the person's next.
// A step that fails leaves the rest, the record among them, for the next
// retirement.
func (s *server) retireDisk(athanor string, marked bool) error {
	defer s.lockDisk(athanor)()
	s.mu.Lock()
	s.keptMaps()
	d := s.disks[athanor]
	s.mu.Unlock()
	if d == nil || marked && !d.Removing {
		return nil
	}
	if d.Form != home.FormNone {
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

// stepped tells a test's onStep that a removal, or a VM's waking, passed step.
func (s *server) stepped(step string) {
	if s.onStep != nil {
		s.onStep(step)
	}
}

// finishRemovals finishes, from the keeper's start on (giveWall), every
// removal a keeper killed part way left.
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
		// One removed by an ask meanwhile answers neither.
		if state, code := s.finishRemoval("the keeper's start", a); state == protocol.DiskRemoving || code != "" {
			s.log.Error("a disk marked as being removed is not removed at the keeper's start (%s): its person's sessions are refused", code)
		}
	}
}
