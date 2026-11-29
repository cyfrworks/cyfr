// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"slices"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
)

// A kill of a start whose take waits inside the pool on its own runner's
// spawn, the keeper refusing runners, withdraws the take: its runner gives
// its place up at once, the kill is ok, and the start answers unavailable
// with no sentence, its work given to no runner.
func TestAKillOfATakeWaitingOnARefusedPoolWithdrawsIt(t *testing.T) {
	refusing := func(o *ServiceOptions) {
		o.Keeper.(*poolKeeper).set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: "memory_unavailable"} })
	}
	r := startService(t, refusing)
	r.waitUntil("the refusal in the status", func() bool { return r.status()["refusal"] != nil })
	r.keeper.set(func(k *poolKeeper) { k.refuseSpawn, k.holdPlaces = nil, true })
	a := r.attempt(component(t, "echo.wasm"))
	answered := make(chan [2]string, 1)
	go func() {
		status, answer := r.start(a)
		answered <- [2]string{itoa(status), answer}
	}()
	var place string
	r.waitUntil("the take waiting on its runner's held place", func() bool {
		for _, p := range r.svc.pool.Runners() {
			if p.Waited == a.Assignment.ExecutionID && slices.Contains(r.keeper.heldPlaces(), p.ID) {
				place = p.ID
				return true
			}
		}
		return false
	})
	if status, answer := r.kill(a.Assignment.ExecutionID); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	r.waitUntil("the place given up", func() bool { return !slices.Contains(r.keeper.heldPlaces(), place) })
	if got := <-answered; got != [2]string{"503", unavailableAnswer} {
		t.Fatalf("the killed start was answered %v", got)
	}
	if len(r.given(a)) != 0 {
		t.Fatal("the killed start's work was given")
	}
}

// What the pool tells of a runner whose assign is in flight is read once
// the assign is answered, in the order it came, as if the assign had
// answered first: a child and an exit the pool tells while the keeper holds
// the assign are the subtree's, and its report names the root and the
// child.
func TestWhatThePoolTellsOfARunnerWhoseAssignIsInFlightIsReadAfterItsOutcome(t *testing.T) {
	r := startService(t)
	gate := make(chan struct{})
	r.keeper.set(func(k *poolKeeper) { k.runGate = gate })
	a := r.attempt(component(t, "echo.wasm"))
	answered := make(chan [2]string, 1)
	go func() {
		status, answer := r.start(a)
		answered <- [2]string{itoa(status), answer}
	}()
	h := r.runnerOf(a.Assignment.ExecutionID)
	r.waitUntil("the run assign held", func() bool {
		r.keeper.mu.Lock()
		defer r.keeper.mu.Unlock()
		for _, req := range r.keeper.asked {
			if req.Type == protocol.TypeAssign && req.Kind == protocol.KindRun && req.Place == h.ID() {
				return true
			}
		}
		return false
	})
	// The pool's word of the runner, ahead of the assign's answer.
	r.svc.box.Put(serviceMsg{pool: &PoolEvent{Kind: PoolChild, Runner: h, Message: runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"}}})
	r.svc.box.Put(serviceMsg{pool: &PoolEvent{Kind: PoolExit, Runner: h, Message: runnerwire.Exit{Runner: h.ID(), Open: []string{}}}})
	_ = r.attempts() // the service has read both before the gate opens
	close(gate)
	if got := <-answered; got != [2]string{"200", okAnswer} {
		t.Fatalf("the start was answered %v", got)
	}
	equal(t, "the report's attempts", sorted(attemptsOf(r.report())), sorted([]string{a.Assignment.Attempt, "att_child"}))
}
