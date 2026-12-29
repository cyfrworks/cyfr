// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/vm"
)

// A person's VM's lifetime. It boots at the first session of
// theirs the keeper admits and outlives their last: a program that waited
// its time out ends, and a VM that ended with its last session would boot at
// every later turn. It ends once no session has been at work in it for
// machineIdleFor, or sooner where a start needs its room: a VM with none at
// work is work at rest, which gives way before any start is refused, as idle
// runners do (admission's giveWay), the sessions that wait in it first, or,
// where the keeper has somewhere to save it, asleep with them
// (machine_sleep_linux.go); a VM
// that holds a session is never ended. Every VM
// ends at the keeper's end too, once its sessions are retired
// (endMachines). Its end is asked of the guest's first process, which
// acknowledges it, stops the guest's keeper, writes what the guest has not
// yet written to the person's disk (sync) and resets the guest; one not
// acknowledged, or whose VMM has not exited, within the close's own bound
// is killed, and loses what its guest had not written. Its release follows
// as at any end of a VM (machineEnded).

// machineIdleFor is how long a person's VM may be at rest before it ends,
// far past what a program waits: one constant, no setting. A variable its tests shorten.
var machineIdleFor = 10 * time.Minute

// machineCloseWait bounds a VM's asked end, the close's own wait
// (Prima.LocusBackends.close_wait_ms, admission.RoomWait): past it the VMM
// is killed. A variable its tests shorten.
var machineCloseWait = admission.RoomWait

// endMachine ends m, at rest, for why: only one at rest in the ledger
// (admission's Rests) and with no session left in it, whose end has not begun, so no session or
// operation of the person is cut short, and a start of theirs from here
// boots a VM of its own once this one is released.
func (s *server) endMachine(m *machine, why string) {
	s.mu.Lock()
	idle := m.vm != nil && !m.ending && s.ledger.Rests(m.entry) && s.ledger.Sessions(m.entry) == 0
	if idle {
		m.ending, m.asked = true, why
		m.wake()
	}
	g := m.vm
	s.mu.Unlock()
	if !idle {
		return
	}
	s.log.Info("a person's VM ends: %s", why)
	within := machineCloseWait
	go func() {
		if how := g.End(within); how != vm.EndAcknowledged {
			s.log.Warn("a person's VM's end was not acknowledged within %s: %s", within, how)
		}
	}()
}

// endMachines ends every person's VM at the keeper's end, once every
// session is retired and before the roles' groups are killed (serve): a
// VMM the group kill ends loses what its guest had not yet written to the
// person's disk. Each VM standing is asked to end as an idle one is, and one
// whose end began already is waited for, each within the close's own bound
// and all at once, so the keeper's end waits that bound once, not once for
// each; past it the VMM is killed, and said. A VM still booting is left to
// the group kill: no session has run in it.
func (s *server) endMachines() {
	type ending struct {
		g     guestVM
		asked bool
		// gone closes at the end of one whose VMM is ended or begun for its
		// sleep or its waking, which its VMM's end is not; nil for any other.
		gone chan struct{}
	}
	var all []ending
	s.mu.Lock()
	for _, last := range s.vms {
		// A person's VM that ends is followed by the one that waits for
		// its release (machineFor), so it is that one's prev, or the
		// person's entry again once that one went unbooted (forgetUnbooted).
		for _, m := range []*machine{last, last.prev} {
			if m == nil || m.vm == nil {
				continue
			}
			if m.handing != nil {
				// It neither sleeps nor runs on: what is under way finds
				// that its end has begun (rester).
				m.ending = true
				m.wake()
				all = append(all, ending{g: m.vm, gone: m.gone})
				continue
			}
			select {
			case <-m.vm.Done():
				continue
			default:
			}
			all = append(all, ending{g: m.vm, asked: !m.ending})
			if !m.ending {
				m.asked = "the keeper ends"
			}
			m.ending = true
			m.wake()
		}
	}
	s.mu.Unlock()
	within := machineCloseWait
	var wg sync.WaitGroup
	for _, e := range all {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if e.gone != nil {
				e.g.Kill()
				select {
				case <-e.gone:
				case <-time.After(within):
					s.log.Warn("a person's VM on its way to or from its sleep had not ended within %s", within)
				}
				return
			}
			if e.asked {
				s.log.Info("a person's VM ends: the keeper ends")
				if how := e.g.End(within); how != vm.EndAcknowledged {
					s.log.Warn("a person's VM's end was not acknowledged within %s: %s", within, how)
				}
				return
			}
			select {
			case <-e.g.Done():
			case <-time.After(within):
				e.g.Kill()
				s.log.Warn("a person's VM whose end began before the keeper's had not ended within %s: killed", within)
			}
		}()
	}
	wg.Wait()
}

// giveWay ends an idle VM the admission asked room of, or has one that a
// session waits in put to sleep (tendMemory).
func (s *server) giveWay(m *machine) {
	s.endMachine(m, "it held no session, and other work needs its room")
	m.wake()
}

// endIdleMachines ends every VM at rest for machineIdleFor (endMachine
// decides).
func (s *server) endIdleMachines() {
	s.mu.Lock()
	var idle []*machine
	for _, m := range s.vms {
		if m.vm != nil && !m.ending && s.ledger.RestsFor(m.entry, now()) >= machineIdleFor {
			idle = append(idle, m)
		}
	}
	s.mu.Unlock()
	for _, m := range idle {
		s.endMachine(m, "it held no session for "+machineIdleFor.String())
	}
}
