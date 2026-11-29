// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
)

// The pool over the checkout's runner.

// realRunner runs the pool's runners as the runner program.
func realRunner(o *PoolOptions) { o.Command = nil }

// run takes a runner for athanor and has it run c through to its clean
// completion, which the pool tells.
func (p *poolRig) run(athanor string, c []byte) *Handle {
	p.t.Helper()
	w, a := p.work(athanor, c)
	h := p.take(athanor, a.Assignment.ExecutionID)
	if err := h.Assign(w); err != nil {
		p.t.Fatalf("the assign answered %v", err)
	}
	e := p.until(of(h, PoolComplete), "the run's completion")
	if complete := e.Message.(runnerwire.Complete); !complete.Clean || complete.ExecutionID != a.Assignment.ExecutionID {
		p.t.Fatalf("the run completed %+v", complete)
	}
	return h
}

// The runner's own guard of reuse: a runner kept for one athanor that is
// assigned another's work (a call the service never makes, made here past
// the pool's pick) refuses it, says it exits with nothing open and ends; the
// pool taints it, it is released, and no take is given it again.
func TestAnAssignForAnotherAthanorIsRefusedByTheRunnerWhichIsTaintedAndNeverGivenAgain(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k, realRunner)
	echo := component(t, "echo.wasm")
	h := p.run("ath_a", echo)
	p.waitUntil("the runner idle", func() bool { return p.state(h) == "idle" })
	if again := p.take("ath_a", "exec_again"); again != h {
		t.Fatal("ath_a's take got another runner")
	}
	w, _ := p.work("ath_b", echo)
	if err := h.Assign(w); err != nil {
		t.Fatalf("the assign answered %v", err)
	}
	exit := p.until(of(h, PoolExit), "the runner's exit").Message.(runnerwire.Exit)
	if exit.Runner != h.ID() || len(exit.Open) != 0 {
		t.Fatalf("the runner said it exits %+v", exit)
	}
	p.left(h)
	if !p.log.has("for another athanor than its first subtree's; ending") {
		t.Fatalf("the runner did not say why it ended: %v", p.log.all())
	}
	if next := p.take("ath_a", "exec_next"); next == h {
		t.Fatal("the runner was given again")
	}
	equal(t, "what was told of it", p.told(h), []string{"complete", "exit"})
}

// A handle's panic fails its runner alone: the pool taints it and holds it
// until the keeper's release, while a sibling's run completes and its runner
// is kept for its athanor.
func TestAHandlesPanicTaintsAndHoldsItsRunnerWhileASiblingsRunCompletes(t *testing.T) {
	k := newPoolKeeper(t)
	k.holdAll = true
	var id atomic.Value
	p := startPool(t, k, realRunner, panicOnce(RunnerMessage, &id))
	echo := component(t, "echo.wasm")
	x := p.fresh()
	equal(t, "the panicking runner", id.Load(), x.ID())
	wx, ax := p.work("ath_a", echo)
	if h := p.take("ath_a", ax.Assignment.ExecutionID); h != x {
		t.Fatal("the take got another runner than the fresh one")
	}
	wy, ay := p.work("ath_b", echo)
	y := p.take("ath_b", ay.Assignment.ExecutionID)
	if err := x.Assign(wx); err != nil {
		t.Fatal(err)
	}
	if err := y.Assign(wy); err != nil {
		t.Fatal(err)
	}
	if g := p.gone(x); g.Kind != GoneFailed {
		t.Fatalf("the failed runner ended %+v", g)
	}
	p.until(of(y, PoolComplete), "the sibling's completion")
	p.waitUntil("the sibling kept", func() bool { return p.state(y) == "idle" })
	p.heldFor(x, 500*time.Millisecond)
	if again := p.take("ath_b", "exec_b2"); again != y {
		t.Fatal("the sibling's athanor got another runner")
	}
	if other := p.take("ath_a", "exec_a2"); other == x {
		t.Fatal("the failed runner was given again")
	}
	k.retireAll()
	p.left(x)
}
