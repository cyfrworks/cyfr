// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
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
	a := r.attempt(reagent(t, "echo.wasm"))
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
	// At the kill, well inside the place's own wait for room (placeWait).
	r.waitWithin(5*time.Second, "the place given up at the kill", func() bool { return !slices.Contains(r.keeper.heldPlaces(), place) })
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
	a := r.attempt(reagent(t, "echo.wasm"))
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
	r.svc.box.Put(serviceMsg{pool: &PoolEvent{Kind: PoolChild, Runner: h, Message: runnerwire.Child{ExecutionID: r.host.ID("exec_child"), Attempt: r.host.ID("att_child")}}})
	r.svc.box.Put(serviceMsg{pool: &PoolEvent{Kind: PoolExit, Runner: h, Message: runnerwire.Exit{Runner: h.ID(), Open: []string{}}}})
	_ = r.attempts() // the service has read both before the gate opens
	close(gate)
	if got := <-answered; got != [2]string{"200", okAnswer} {
		t.Fatalf("the start was answered %v", got)
	}
	equal(t, "the report's attempts", sorted(attemptsOf(r.report())), sorted([]string{a.Assignment.Attempt, r.host.ID("att_child")}))
}

// waitWithin waits for cond within d, a bound the test's own.
func (r *serviceRig) waitWithin(d time.Duration, what string, cond func() bool) {
	r.t.Helper()
	deadline := time.Now().Add(d)
	for !cond() {
		if time.Now().After(deadline) {
			r.t.Fatalf("no %s within %v", what, d)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of a condition only the keeper's state shows
	}
}

// heldStart posts a's start with every run assign held at a gate the test
// opens, and answers the start's answer when it comes, the gate, and the
// runner the start was given, once its run assign is held.
func (r *serviceRig) heldStart(a runtimetest.Attempt) (answered chan [2]string, gate chan struct{}, h *Handle) {
	r.t.Helper()
	gate = make(chan struct{})
	r.keeper.set(func(k *poolKeeper) { k.runGate = gate })
	answered = make(chan [2]string, 1)
	go func() {
		status, answer := r.start(a)
		answered <- [2]string{itoa(status), answer}
	}()
	h = r.runnerOf(a.Assignment.ExecutionID)
	r.waitUntil("the run assign held", func() bool { return slices.Contains(r.runAsks(), h.ID()) })
	return answered, gate, h
}

// A kill read while a start's assign is in flight, the assign then reaching
// its runner: the runner is held all the same, the start answers 503, and
// its end is reported naming its root and the child it said it started.
func TestAKillWhileAStartsAssignIsInFlightHoldsItsRunnerAndItsEndIsReported(t *testing.T) {
	r := startService(t)
	a := r.attempt(reagent(t, "echo.wasm"))
	answered, gate, h := r.heldStart(a)
	if status, answer := r.kill(a.Assignment.ExecutionID); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	// What the pool tells of the runner meanwhile: it started a child, and
	// it exits.
	r.svc.box.Put(serviceMsg{pool: &PoolEvent{Kind: PoolChild, Runner: h, Message: runnerwire.Child{ExecutionID: r.host.ID("exec_child"), Attempt: r.host.ID("att_child")}}})
	r.svc.box.Put(serviceMsg{pool: &PoolEvent{Kind: PoolExit, Runner: h, Message: runnerwire.Exit{Runner: h.ID(), Open: []string{}}}})
	_ = r.attempts()
	close(gate)
	if got := <-answered; got != [2]string{"503", unavailableAnswer} {
		t.Fatalf("the killed start was answered %v", got)
	}
	equal(t, "the report's attempts", sorted(attemptsOf(r.report())), sorted([]string{a.Assignment.Attempt, r.host.ID("att_child")}))
}

// A second start of an execution whose start is still under way is
// malformed: the execution runs once, on one runner.
func TestASecondStartOfAnExecutionUnderWayIsMalformedAndItRunsOnce(t *testing.T) {
	r := startService(t)
	a := r.attempt(reagent(t, "echo.wasm"))
	answered, gate, h := r.heldStart(a)
	if status, answer := r.start(a); status != 200 || answer != malformedAnswer {
		t.Fatalf("the second start was answered %d %s", status, answer)
	}
	close(gate)
	if got := <-answered; got != [2]string{"200", okAnswer} {
		t.Fatalf("the first start was answered %v", got)
	}
	r.waitUntil("the work written", func() bool { return len(r.given(a)) >= 1 })
	equal(t, "the runners given it", r.given(a), []string{h.ID()})
	equal(t, "the runners asked to run it", r.runAsks(), []string{h.ID()})
}

// A complete naming another execution than the runner's root ends the
// subtree, which is reported at once, root and children, unclean or clean:
// the pool took the runner back at it, and tells nothing more of it.
func TestACompleteNamingAnotherExecutionIsReportedCleanOrNot(t *testing.T) {
	for _, clean := range []bool{false, true} {
		r := startService(t)
		a := r.attempt(reagent(t, "echo.wasm"))
		h := r.running(a)
		r.frame(h, runnerwire.Child{ExecutionID: r.host.ID("exec_child"), Attempt: r.host.ID("att_child")})
		r.waitUntil("the child held", func() bool { return slices.Contains(r.attempts(), r.host.ID("att_child")) })
		r.frame(h, runnerwire.Complete{ExecutionID: r.host.ID("exec_someone_else"), Clean: clean})
		equal(t, "the report's attempts", sorted(attemptsOf(r.report())), sorted([]string{a.Assignment.Attempt, r.host.ID("att_child")}))
		r.waitUntil("nothing held", func() bool { return len(r.attempts()) == 0 })
	}
}

// A clean completion of the runner's own root is not reported, a child
// cancelled before it or not: CYFR closed the subtree.
func TestACleanCompletionOfItsRootIsNotReportedThoughAChildWasCancelled(t *testing.T) {
	r := startService(t)
	a := r.attempt(reagent(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Child{ExecutionID: r.host.ID("exec_child"), Attempt: r.host.ID("att_child")})
	r.waitUntil("the child held", func() bool { return slices.Contains(r.attempts(), r.host.ID("att_child")) })
	if status, answer := r.kill(r.host.ID("exec_child")); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	r.frame(h, runnerwire.Complete{ExecutionID: a.Assignment.ExecutionID, Clean: true})
	r.waitUntil("nothing held", func() bool { return len(r.attempts()) == 0 })
	r.awaitReports()
	if got := r.reports(); len(got) != 0 {
		t.Fatalf("a clean completion was reported: %v", got)
	}
}

// A report names each attempt once: a child the runner says holds its
// root's own attempt adds nothing to it.
func TestAReportNamesEachAttemptOnce(t *testing.T) {
	r := startService(t)
	a := r.attempt(reagent(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Child{ExecutionID: r.host.ID("exec_child"), Attempt: a.Assignment.Attempt},
		runnerwire.Exit{Runner: h.ID(), Open: []string{a.Assignment.Attempt}})
	equal(t, "the report's attempts", attemptsOf(r.report()), []string{a.Assignment.Attempt})
}

// A runner whose handle fails on its own, here its panic as it is told the
// runner started a child, is still reported to CYFR, once, under the runner
// the service assigned and naming the root it held: the handle releases
// the runner with no grace, the runner leaves the pool, and the service
// holds nothing of it.
func TestARunnerWhoseHandleFailsOnItsOwnIsReportedOnce(t *testing.T) {
	host := runtimetest.Start(t)
	r := startServiceFor(t, host, handlePanicsAtChild(host.ID("exec_panic")))
	a := r.attempt(reagent(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Child{ExecutionID: r.host.ID("exec_panic"), Attempt: r.host.ID("att_panic")})
	report := r.report()
	equal(t, "the report's runner and attempts", []any{report["runner"], attemptsOf(report)},
		[]any{h.ID(), []string{a.Assignment.Attempt}})
	if !r.log.has("runner " + h.ID() + "'s handle failed") {
		t.Fatalf("the handle's failure was not logged: %v", r.log.all())
	}
	r.waitUntil("its release with no grace", func() bool { return slices.Contains(r.keeper.released(), h.ID()+" 0") })
	r.waitUntil("the runner gone from the pool", func() bool { return r.stateOf(h) == "" })
	r.waitUntil("nothing held", func() bool { return len(r.attempts()) == 0 })
	r.awaitReports()
	if got := r.reports(); len(got) != 1 {
		t.Fatalf("the host saw %d reports: %v", len(got), got)
	}
}

// handlePanicsAtChild has the handle of the service's runner that is told
// it started the child execution panic as it tells its owner, once.
func handlePanicsAtChild(execution string) func(*ServiceOptions) {
	var panicked atomic.Bool
	return func(o *ServiceOptions) {
		inner := o.pool
		o.pool = func(po *PoolOptions) {
			inner(po)
			po.handle = func(ho *HandleOptions) {
				owner := ho.Owner
				ho.Owner = func(e HandleEvent) {
					if c, isChild := e.Message.(runnerwire.Child); isChild && c.ExecutionID == execution && panicked.CompareAndSwap(false, true) {
						panic("the handle's own failure")
					}
					owner(e)
				}
			}
		}
	}
}
