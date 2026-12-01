// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import "sync"

// slots are the builds that may run at once: one cap
// (LOCUS_BUILDS_MAX_CONCURRENT) for every athanor's builds, and each
// athanor's alike, so one athanor may hold every slot and one counter is
// the whole rule (Locus.BuildSlots, whose cap for an athanor is its total).
// A slot is taken or refused at once, never waited for, and only a build's
// owner gives its own back. A counter under a lock holds no I/O and waits
// on nothing, so it is no owner of its own.
type slots struct {
	mu   sync.Mutex
	cap  int
	held int
}

// take takes a slot, or answers false at the cap.
func (s *slots) take() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.held >= s.cap {
		return false
	}
	s.held++
	return true
}

// give gives a slot taken back.
func (s *slots) give() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held--
}

// taken is how many slots are held now.
func (s *slots) taken() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.held
}
