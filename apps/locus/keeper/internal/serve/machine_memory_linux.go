// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"context"
	"errors"
	"fmt"
	"net"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// A person's VM's memory. It may hold what the ledger let it (Entry.Room),
// which its guest's first process holds its programs to and asks to change
// (cmd/cyfr-guest's keepMemory): more before they need it, less once they
// do not. What its VMM has plugged is another number, since programs size
// themselves by the memory they see while plugged memory costs the host
// only its map until it is touched: a VM with a session shows shownMiB,
// and always more than it may hold; one at rest has little beside its
// boot's. A quiet one gives memory back beside (machine_balloon_linux.go).
const (
	// shownMiB is the least memory a session's programs see.
	shownMiB = 4096
	// aheadMiB is what is plugged beyond what a VM with a session may
	// hold, so a program that takes memory does not wait for it to be
	// plugged; restAheadMiB that of a VM at rest with no session in it, or
	// quiet.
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

// shows is the memory m, in phase, is to have plugged in all, in MiB: what
// it may hold and beyond, and shownMiB where a session is in it or just left,
// unless it is quiet; s.mu is held.
func (s *server) shows(m *machine, phase admission.Phase) int {
	holds := guestMiB(m.entry.Room())
	if phase == admission.Quiet || len(m.sessions) == 0 && s.ledger.RestsFor(m.entry, now()) >= shownFor {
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
// plugged what it is to show, and has a quiet VM give memory back (tended),
// for the VM's life: what is plugged and what the balloon holds change here
// alone, one after the other. A guest that stops asking would hold what it no
// longer may, so its connection's end ends the VM.
func (s *server) tendMemory(m *machine) {
	s.mu.Lock()
	g := m.vm
	s.mu.Unlock()
	line, err := s.followMemory(m, g, vm.ReadyWait)
	if err != nil {
		s.memoryLost(m, err)
		return
	}
	defer func() { line.close() }()
	answered, mem := -1, tended{s: s, m: m, vm: g}
	for {
		s.mu.Lock()
		settled, holds := m.settled, guestMiB(m.entry.Room())
		s.mu.Unlock()
		if settled != answered {
			s.heldChanged()
			if err := line.say(holds); err != nil {
				s.memoryLost(m, err)
				return
			}
			answered = settled
		}
		again, err := mem.look()
		late := memoryAPITimedOut(err)
		if err != nil && !late {
			s.memoryLost(m, err)
			return
		}
		if late {
			// A synchronous disk flush can stall Firecracker's API while its
			// guest still runs. Give memory restoration a fresh window once
			// the API answers. The guest connection still reports its loss.
			if !mem.returning.IsZero() {
				mem.returning = time.Now()
			}
		} else if r := s.restOf(&mem, line); r != nil {
			// It has slept and woken, or was not to be put to sleep: what
			// follows its memory now is what it is left with.
			if line = r.sleep(); line == nil {
				return
			}
			answered = -1
			continue
		}
		var soon <-chan time.Time
		if late {
			soon = time.After(lookRest)
		} else if again {
			soon = time.After(balloonPoll)
		}
		select {
		case <-m.tend:
		case <-soon:
		case err := <-line.failed:
			s.memoryLost(m, err)
			return
		case <-m.gone:
			return
		}
	}
}

func memoryAPITimedOut(err error) bool {
	var timeout interface{ Timeout() bool }
	return errors.As(err, &timeout) && timeout.Timeout()
}

// memoryLine is the connection over which a guest asks for memory and is told
// what it may hold.
type memoryLine struct {
	conn   net.Conn
	failed chan error
}

// followMemory connects to g, m's VM, within the given time, and asks the
// ledger what its guest asks for until the connection ends.
func (s *server) followMemory(m *machine, g guestVM, within time.Duration) (*memoryLine, error) {
	conn, err := g.Dial(vm.MemoryPort, within)
	if err != nil {
		return nil, err
	}
	l := &memoryLine{conn: conn, failed: make(chan error, 1)}
	go func() {
		lines := vm.NewMemoryLines(conn)
		for {
			mib, err := lines.Next()
			if err != nil {
				l.failed <- err
				return
			}
			s.mu.Lock()
			s.admit(s.ledger.Grow(m.entry, uint64(min(mib, m.ceiling))<<20+vm.GroupSlackBytes, now()))
			s.mu.Unlock()
			time.Sleep(askRest) // a guest's pace, not a wait for an event
		}
	}()
	return l, nil
}

// say tells the guest what it may hold, in MiB.
func (l *memoryLine) say(mib int) error {
	_ = l.conn.SetWriteDeadline(time.Now().Add(memoryWait))
	_, err := l.conn.Write(vm.MemoryLine(mib))
	return err
}

func (l *memoryLine) close() {
	if l != nil {
		_ = l.conn.Close()
	}
}

// memoryLost ends m, whose memory no one holds to the ledger any more,
// unless it is ending.
func (s *server) memoryLost(m *machine, err error) {
	select {
	case <-m.gone:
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
	want, g := m.plug(min(shownMiB, m.ceiling)), m.vm
	s.mu.Unlock()
	if want == 0 {
		return
	}
	for deadline := time.Now().Add(shownWait); ; time.Sleep(askRest) {
		got, err := g.Plugged(context.Background())
		if err != nil || got >= want {
			return
		}
		if time.Now().After(deadline) {
			s.log.Warn("a person's VM shows a session %d MiB less than it is to: its guest has not plugged it within %s", want-got, shownWait)
			return
		}
	}
}
