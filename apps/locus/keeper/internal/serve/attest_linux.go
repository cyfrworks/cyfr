// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"fmt"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/attested"
)

// handleAttest answers the role that runs people's programs what this Locus says
// of the VM that the session of a place is in (package attested), signed by the
// key its homes know it by, which that role never has: a home goes on with a
// program that waited on this word and on no other. A VM that sleeps wakes for it
// where the role says so, as for any work, and is answered once it runs.
func (s *server) handleAttest(c *client, req *protocol.Request) {
	s.mu.Lock()
	var m *machine
	p := c.places[req.Place]
	held := p != nil && p.spawn != nil
	if held {
		m = p.machine
	}
	s.mu.Unlock()
	if !held || !s.servesHomes() || !c.role.spec.Kept {
		s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
		return
	}
	if m == nil {
		s.send(c, protocol.NewAttested(req.ID, nil))
		return
	}
	go func() {
		if *req.Wakes && !s.awaitWhole(m) {
			s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
			return
		}
		said, runs, err := s.attests(m, req)
		if err != nil {
			s.log.Error("what a person's VM is cannot be said: %v", err)
		}
		if !runs || err != nil {
			s.send(c, protocol.NewError(req.ID, "", protocol.CodeUnavailable))
			return
		}
		s.send(c, protocol.NewAttested(req.ID, said))
	}()
}

// attests is what is said of m for req, nil where its disk's record has no
// identity of it, and whether m runs: nothing is said of one that sleeps or whose
// end has begun.
func (s *server) attests(m *machine, req *protocol.Request) (*protocol.AttestedVM, bool, error) {
	s.mu.Lock()
	runs := m.vm != nil && m.checkpoint == nil && !s.endBegan(m)
	d := s.disks[m.athanor]
	var is attested.VM
	if runs && d != nil {
		is = attested.VM{Incarnation: d.Incarnation, Checkpoint: d.Checkpoint, Resumed: d.Checkpoint > m.since}
	}
	s.mu.Unlock()
	if !runs || is.Incarnation == "" {
		return nil, runs, nil
	}
	statement, err := attested.Statement(is, attested.Of{Athanor: m.athanor, Service: s.locus.Name, Boot: req.Boot, Generation: req.Generation})
	if err != nil {
		return nil, true, fmt.Errorf("its statement: %w", err)
	}
	return &protocol.AttestedVM{Incarnation: is.Incarnation, Checkpoint: is.Checkpoint, Resumed: is.Resumed, Signature: s.locus.Sign(statement)}, true, nil
}
