// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"time"
)

// The test build's control of a pool, read from outside it: the runners it
// holds, and every busy runner ended and retired. A test's end must know no
// runner of the work it started is left, since one still running a subtree
// could make its next host call after the test moved on. The shipped binary
// has none of it.

// PoolRunner is one runner as its pool holds it.
type PoolRunner struct {
	Handle      *Handle
	ID          string
	State       string // spawning, fresh, idle, busy, tainted, retiring or refused
	Athanor     string
	ExecutionID string
	Waited      string // the execution of the take that waits on it, if one does
	Placed      bool
}

var stateNames = map[runnerState]string{
	spawning: "spawning", fresh: "fresh", idle: "idle", busy: "busy",
	tainted: "tainted", retiring: "retiring", refused: "refused",
}

// Runners is every runner the pool holds, read once it has handled what it
// was sent before; a pool that has ended holds none.
func (p *Pool) Runners() []PoolRunner {
	reply := make(chan []PoolRunner, 1)
	p.box.Put(poolMsg{control: func(s *poolState) {
		out := make([]PoolRunner, 0, len(s.runners))
		for _, r := range s.runners {
			pr := PoolRunner{Handle: r.h, ID: r.id, State: stateNames[r.state], Athanor: r.athanor,
				ExecutionID: r.execution, Placed: r.placed}
			if r.waiter != nil {
				pr.Waited = r.waiter.take.ExecutionID
			}
			out = append(out, pr)
		}
		reply <- out
	}})
	select {
	case out := <-reply:
		return out
	case <-p.done:
		return nil
	}
}

// RetireBusy taints every busy runner with no grace and answers, once no
// runner is left being ended, each released by its keeper, the ids of the
// runners it tainted, in the pool's order; fresh and idle runners stay. It
// answers ctx's error past ctx.
func (p *Pool) RetireBusy(ctx context.Context) ([]string, error) {
	ended := []string{}
	for _, r := range p.Runners() {
		if r.State == "busy" {
			p.Taint(r.ID, 0, r.ExecutionID)
			ended = append(ended, r.ID)
		}
	}
	for {
		left := false
		for _, r := range p.Runners() {
			left = left || r.State == "tainted" || r.State == "retiring"
		}
		if !left {
			return ended, nil
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(20 * time.Millisecond):
		}
	}
}
