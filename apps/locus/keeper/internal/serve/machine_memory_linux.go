// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"errors"
	"fmt"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/cgroup"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// A person's VM's memory. It may hold what the ledger let it (Entry.Room),
// which its guest's first process holds its programs to and asks to change
// (cmd/cyfr-guest's keepMemory): more before they need it, less once they
// do not. What its VMM has plugged is another number, since programs size
// themselves by the memory they see while plugged memory costs the host
// only its map until it is touched: a VM with a session shows shownMiB,
// and always more than it may hold; one at rest has little beside its
// boot's.
const (
	// shownMiB is the least memory a session's programs see.
	shownMiB = 4096
	// aheadMiB is what is plugged beyond what a VM with a session may
	// hold, so a program that takes memory does not wait for it to be
	// plugged; restAheadMiB that of a VM at rest.
	aheadMiB     = 1024
	restAheadMiB = 512
	// shownFor is how long after its last session's work a VM is still shown
	// so, so the next message of a thread finds it as it was.
	shownFor = 5 * time.Second
	// shownWait bounds a session's wait for the memory it is to see.
	shownWait = time.Second
	// memoryWait bounds a line's write to the guest, and how long the end of
	// its connection may be its VM's own, not yet seen.
	memoryWait = time.Second
	// askRest is the least time between two asks of one guest.
	askRest = time.Millisecond
	// slowEvery is how long the bound on a VM's files stands while its VMM's
	// group tells of nothing.
	slowEvery = time.Second
)

// machineCeiling is the most memory, in MiB, the guest of a VM made now may
// ever have. The whole VM, its VMM's own memory too, holds no more than the
// operator's ceiling on a person's sessions, most, as what makes the VM
// names it, or admission.MachineCeilingBytes for nil, nor than the pool's
// rest.
func (s *server) machineCeiling(most *uint64) int {
	ceiling := admission.MachineCeilingBytes
	if most != nil {
		ceiling = *most
	}
	return max(guestMiB(min(ceiling, s.rest)), vm.PlugMiB)
}

// wake has m's memory looked at again (tendMemory).
func (m *machine) wake() {
	select {
	case m.tend <- struct{}{}:
	default:
	}
}

// shows is the memory m is to have plugged in all, in MiB: what it may
// hold and beyond, and shownMiB where a session is in it or just left; s.mu
// is held.
func (s *server) shows(m *machine) int {
	holds := guestMiB(m.entry.Room())
	if len(m.sessions) == 0 && s.ledger.RestsFor(m.entry, now()) >= shownFor {
		return min(holds+restAheadMiB, m.ceiling)
	}
	return min(max(holds+aheadMiB, shownMiB), m.ceiling)
}

// plug is shown, in MiB, less what m booted with, in whole steps.
func (m *machine) plug(shown int) int {
	return (max(shown-vm.BootMiB(m.ceiling), 0) + vm.PlugMiB - 1) / vm.PlugMiB * vm.PlugMiB
}

// guestMiB is what a guest may hold of a room its VMM shares.
func guestMiB(room uint64) int { return int((room - min(room, vm.GroupSlackBytes)) >> 20) }

// tendMemory answers m's guest's asks for memory by the ledger and keeps
// plugged what it is to show, for the VM's life. A guest that stops asking
// would hold what it no longer may, so its connection's end ends the VM.
func (s *server) tendMemory(m *machine) {
	conn, err := m.vm.Dial(vm.MemoryPort, vm.ReadyWait)
	if err != nil {
		s.memoryLost(m, err)
		return
	}
	defer conn.Close()
	go s.slowWrites(m)
	failed := make(chan error, 1)
	go func() {
		lines := vm.NewMemoryLines(conn)
		for {
			mib, err := lines.Next()
			if err != nil {
				failed <- err
				return
			}
			s.mu.Lock()
			s.admit(s.ledger.Grow(m.entry, uint64(min(mib, m.ceiling))<<20+vm.GroupSlackBytes, now()))
			s.mu.Unlock()
			time.Sleep(askRest) // a guest's pace, not a wait for an event
		}
	}()
	answered, plugged := -1, 0
	for {
		s.mu.Lock()
		settled, holds, plug := m.settled, guestMiB(m.entry.Room()), m.plug(s.shows(m))
		s.mu.Unlock()
		if settled != answered {
			_ = conn.SetWriteDeadline(time.Now().Add(memoryWait))
			if _, err := conn.Write(vm.MemoryLine(holds)); err != nil {
				s.memoryLost(m, err)
				return
			}
			answered = settled
		}
		if plug != plugged {
			if err := m.vm.Plug(plug); err != nil {
				s.memoryLost(m, err)
				return
			}
			plugged = plug
		}
		select {
		case <-m.tend:
		case err := <-failed:
			s.memoryLost(m, err)
			return
		case <-m.vm.Done():
			return
		}
	}
}

// slowWrites has the kernel slow m's VMM while it holds more files than it
// may beside its own memory (Ledger.Files), for the VM's life. What a guest
// writes to its disk is the page cache of the disk's image on the host until
// it is written out, and comes faster than a disk takes it. The kernel's own
// limit on such pages goes by counts seconds old, so without this one they
// fill the pool, where there is nothing to give back in time and the kernel
// ends the largest VM.
//
// The bound follows what the VM holds itself, read again as soon as the VMM
// passes it: the thread that writes the disk also gives back what the guest
// frees, so a VM held to its own memory could not give any back.
//
// What fails of it is said once, until all of it works again, and tried
// again each slowEvery, the last bound standing meanwhile. It ends no VM:
// what a VM may hold is tendMemory's to keep, and the pool's end the
// kernel's.
func (s *server) slowWrites(m *machine) {
	var alarm *cgroup.Alarm
	defer func() {
		if alarm != nil {
			alarm.Close()
		}
	}()
	failing := false
	for {
		var err error
		if alarm == nil {
			alarm, err = m.vm.Alarm()
		}
		if err = errors.Join(err, s.slow(m)); err == nil {
			err = alarm.Wait(slowEvery)
		}
		if err != nil {
			select {
			case <-m.vm.Done():
			case <-time.After(slowEvery):
			}
		}
		select {
		case <-m.vm.Done():
			return
		default:
		}
		if err != nil && !failing {
			s.log.Warn("the bound on a person's VM's files is not followed, and is tried again each %s: %v", slowEvery, err)
		}
		failing = err != nil
	}
}

// slow bounds m's files by what it holds now. The group of a VM that has
// ended is not written to: its name may be another's by then.
func (s *server) slow(m *machine) error {
	use, err := m.vm.Used()
	if err != nil {
		return err
	}
	s.mu.Lock()
	files := s.ledger.Files(m.entry, use.Bytes)
	s.mu.Unlock()
	select {
	case <-m.vm.Done():
		return nil
	default:
		return m.vm.Slow(use.Bytes + files)
	}
}

// memoryLost ends m, whose memory no one holds to the ledger any more,
// unless it is ending.
func (s *server) memoryLost(m *machine, err error) {
	select {
	case <-m.vm.Done():
		return
	case <-time.After(memoryWait):
	}
	s.mu.Lock()
	ending := m.ending
	s.mu.Unlock()
	if !ending {
		s.loseMachine(m, fmt.Sprintf("its guest's memory is no longer followed: %v", err))
	}
}

// awaitShown waits, at most shownWait, until m has plugged what a session's
// programs are to see.
func (s *server) awaitShown(m *machine) {
	s.mu.Lock()
	want := m.plug(min(shownMiB, m.ceiling))
	s.mu.Unlock()
	if want == 0 {
		return
	}
	for deadline := time.Now().Add(shownWait); ; time.Sleep(askRest) {
		got, err := m.vm.Plugged()
		if err != nil || got >= want {
			return
		}
		if time.Now().After(deadline) {
			s.log.Warn("a person's VM shows a session %d MiB less than it is to: its guest has not plugged it within %s", want-got, shownWait)
			return
		}
	}
}
