// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"slices"
	"testing"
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
