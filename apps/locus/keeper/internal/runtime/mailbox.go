// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import "sync"

// mailbox is an owner's inbox: Put never blocks its sender, so an owner
// that waits on another never holds that other up, and the owner takes what
// came in order from C.
type mailbox[T any] struct {
	mu    sync.Mutex
	queue []T
	ready chan struct{} // has a value while the queue may hold something
}

func newMailbox[T any]() *mailbox[T] { return &mailbox[T]{ready: make(chan struct{}, 1)} }

// Put adds v.
func (m *mailbox[T]) Put(v T) {
	m.mu.Lock()
	m.queue = append(m.queue, v)
	m.mu.Unlock()
	select {
	case m.ready <- struct{}{}:
	default:
	}
}

// C has a value when something may be waiting; Take takes it.
func (m *mailbox[T]) C() <-chan struct{} { return m.ready }

// Take answers what came, oldest first, and empties the box.
func (m *mailbox[T]) Take() []T {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := m.queue
	m.queue = nil
	return out
}
