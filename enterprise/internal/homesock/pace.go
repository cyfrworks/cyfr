// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package homesock

import (
	"context"
	"sync"
	"time"
)

// Pace is how often something is done for one home that others pay for too: Ahead times
// at once, and then one more each time that Each has gone by.
type Pace struct {
	Ahead int
	Each  time.Duration

	mu sync.Mutex
	// next is when as much was done as one each would be.
	next time.Time
}

// Wait waits until it may be done once more, and is whether it may before ctx is over.
func (p *Pace) Wait(ctx context.Context) bool {
	p.mu.Lock()
	if first := time.Now().Add(-time.Duration(p.Ahead) * p.Each); p.next.Before(first) {
		p.next = first
	}
	p.next = p.next.Add(p.Each)
	wait := time.Until(p.next)
	p.mu.Unlock()
	if wait <= 0 {
		return ctx.Err() == nil
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-timer.C:
		return true
	case <-ctx.Done():
		return false
	}
}
