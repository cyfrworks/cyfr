// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
)

// Every way a runner ends, as the pool hears it from its handle and tells
// its owner once (Locus.Runtime.RunnerPoolTest's ends, carried whole).

// attached is a busy runner taken for athanor's execution once its channel
// attached: the floor's, taken once it stands fresh.
func (p *poolRig) attached(athanor, execution string) *Handle {
	p.t.Helper()
	fresh := p.fresh()
	if h := p.take(athanor, execution); h != fresh {
		p.t.Fatalf("the take got %v, not the fresh %v", h, fresh)
	}
	return fresh
}

// attachedAfter is attached, with f done once the floor's runner stands
// fresh and before the take, so the refill behind the take meets what f
// set.
func (p *poolRig) attachedAfter(f func(), athanor, execution string) *Handle {
	p.t.Helper()
	fresh := p.fresh()
	f()
	if h := p.take(athanor, execution); h != fresh {
		p.t.Fatalf("the take got %v, not the fresh %v", h, fresh)
	}
	return fresh
}

func exitedWith(code int, memory *string) keeperclient.Event {
	exit := protocol.NewExited("", &code, nil, memory)
	return keeperclient.Event{Kind: keeperclient.EventExited, Exit: exit}
}

func TestARunnersExitFrameHeardAfterTheKeepersExitedStillReportsItsOpenAttempts(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.attached("ath_a", "exec_1")
	k.neverRetired(h.ID(), func() {
		ps := p.spawnOf(h)
		ps.inject(exitedWith(137, nil))
		p.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{"att_1", "att_child"}})
		ps.inject(keeperclient.Event{Kind: keeperclient.EventControlClosed})
		exit := p.until(of(h, PoolExit), "the exit").Message.(runnerwire.Exit)
		equal(t, "the exit", exit.Open, []string{"att_1", "att_child"})
		p.toldNothingMore(h, 200*time.Millisecond)
	})
}

func TestAnExitedRunnerWhoseControlChannelStaysOpenIsReportedGoneWithinABound(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.attached("ath_a", "exec_1")
	k.neverRetired(h.ID(), func() {
		p.spawnOf(h).inject(exitedWith(137, nil))
		g := p.gone(h)
		if g.Kind != GoneExited || *g.Exit.Code != 137 {
			t.Fatalf("the runner ended %+v", g)
		}
	})
}

// A child a runner says it started after its subtree's end was told (the
// runner killed as it started the child) is the end's: its owner hears
// nothing of it.
func TestAChildHeardAfterItsSubtreesEndWasToldIsNotTold(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.attached("ath_a", "exec_1")
	k.neverRetired(h.ID(), func() {
		p.frame(h, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"})
		child := p.until(of(h, PoolChild), "the child").Message.(runnerwire.Child)
		equal(t, "the child", child, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"})
		p.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{"att_1"}}, runnerwire.Child{ExecutionID: "exec_late", Attempt: "att_late"})
		p.until(of(h, PoolExit), "the exit")
		p.toldNothingMore(h, 200*time.Millisecond)
	})
	equal(t, "what was told", p.told(h), []string{"child", "exit"})
}

func TestAKilledRunnersOwnExitFrameStillReachesItsOwnerOnce(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.attached("ath_a", "exec_1")
	k.neverRetired(h.ID(), func() {
		p.pool.Taint(h.ID(), 1000, "exec_1")
		p.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{"att_1", "att_child"}})
		p.until(of(h, PoolExit), "the exit")
		equal(t, "the counts", p.counts(), "fresh 1 idle 0 busy 0 tainted 1")
	})
	p.left(h)
	p.toldNothingMore(h, 100*time.Millisecond)
	equal(t, "what was told", p.told(h), []string{"exit"})
}

func TestAClosedChannelOrAnExitedProcessWithTheSubtreeAssignedIsReportedGoneOnce(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	// A close has the runner released at once, and it is gone by the end
	// that release brings: killed.
	closed := p.attached("ath_a", "exec_1")
	p.say(closed, "close")
	if g := p.gone(closed); g.Kind != GoneExited || g.Exit.Signal == nil {
		t.Fatalf("the closed runner ended %+v", g)
	}
	// A process ended otherwise than for memory names no memory limit.
	exited := p.attached("ath_a", "exec_2")
	p.say(exited, "exit 1")
	if g := p.gone(exited); g.Kind != GoneExited || *g.Exit.Code != 1 || g.Exit.Memory != nil {
		t.Fatalf("the exited runner ended %+v", g)
	}
	p.left(closed)
	p.left(exited)
	p.toldNothingMore(closed, 100*time.Millisecond)
	equal(t, "what was told", [][]string{p.told(closed), p.told(exited)}, [][]string{{"gone"}, {"gone"}})
}

// The keeper tells the channel's close before the process's end, which
// names the memory limit that ended the runner: its owner hears the limit.
// (Also keeper_memory_test "a runner ended at its bound is tainted, released
// and never handed out again by the pool".)
func TestARunnerEndedForMemoryIsGoneWithTheLimitThatEndedItAndNeverHandedOutAgain(t *testing.T) {
	for _, memory := range []string{protocol.MemoryCap, protocol.MemoryMachine, protocol.MemoryEither} {
		t.Run(memory, func(t *testing.T) {
			k := newPoolKeeper(t)
			p := startPool(t, k)
			h := p.attached("ath_a", "exec_1")
			k.neverRetired(h.ID(), func() {
				ps := p.spawnOf(h)
				ps.inject(keeperclient.Event{Kind: keeperclient.EventControlClosed})
				ps.inject(exitedWith(137, &memory))
				if g := p.gone(h); g.Kind != GoneExited || g.Exit.Memory == nil || *g.Exit.Memory != memory {
					t.Fatalf("the runner ended %+v", g)
				}
				if again := p.take("ath_a", "exec_2"); again == h {
					t.Fatal("the runner ended at its bound was handed out again")
				}
			})
			p.left(h)
			equal(t, "what was told", p.told(h), []string{"gone"})
		})
	}
}

// The keeper's cleanup waits for the reaping before it tells the exit, so
// the end of a runner whose channel closed may come well after the close:
// its owner hears the limit that ended it, and nothing before.
func TestARunnerWhoseChannelClosedAndWhoseProcessMemoryEndsLaterIsGoneWithTheLimit(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.attached("ath_a", "exec_1")
	k.neverRetired(h.ID(), func() {
		p.say(h, "close")
		p.waitUntil("its release asked", func() bool { return strings.Contains(strings.Join(k.released(), ","), h.ID()) })
		p.toldNothingMore(h, 1500*time.Millisecond)
		memory := protocol.MemoryCap
		p.spawnOf(h).inject(exitedWith(137, &memory))
		if g := p.gone(h); g.Kind != GoneExited || *g.Exit.Memory != memory {
			t.Fatalf("the runner ended %+v", g)
		}
	})
	p.left(h)
	equal(t, "what was told", p.told(h), []string{"gone"})
}

func TestAKilledRunnerThatStillCompletesIsHeardOnceAndNeverReturnsToThePool(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.attached("ath_a", "exec_1")
	k.neverRetired(h.ID(), func() {
		p.pool.Taint(h.ID(), 300, "exec_1")
		p.complete(h, "exec_1", true)
		equal(t, "the counts", p.counts(), "fresh 1 idle 0 busy 0 tainted 1")
	})
	p.left(h)
	p.toldNothingMore(h, 100*time.Millisecond)
	equal(t, "what was told", p.told(h), []string{"complete"})
}

func TestEveryBusyRunnerIsOfferedACancelChild(t *testing.T) {
	k := newPoolKeeper(t)
	record := filepath.Join(t.TempDir(), "lines")
	p := startPool(t, k, func(o *PoolOptions) { o.Command = poolRunner(record) })
	a := p.take("ath_a", "exec_1")
	b := p.take("ath_b", "exec_2")
	p.assign(a, "ath_a", component(t, "echo.wasm"))
	p.assign(b, "ath_b", component(t, "echo.wasm"))
	fresh := p.fresh()
	p.pool.CancelChild("exec_child")
	lines := func(h *Handle) []string {
		data, _ := os.ReadFile(record)
		var out []string
		for _, line := range strings.Split(string(data), "\n") {
			if rest, ok := strings.CutPrefix(line, h.ID()+" "); ok {
				out = append(out, rest)
			}
		}
		return out
	}
	for _, h := range []*Handle{a, b} {
		p.waitUntil("the cancel_child read", func() bool { return len(lines(h)) == 2 })
		m, err := runnerwire.Decode([]byte(lines(h)[1]))
		if err != nil {
			t.Fatal(err)
		}
		equal(t, "the second line", m, runnerwire.Message(runnerwire.CancelChild{ExecutionID: "exec_child"}))
	}
	p.pool.CancelChildOf(a.ID(), "exec_one")
	p.waitUntil("the one cancel_child read", func() bool { return len(lines(a)) == 3 })
	time.Sleep(100 * time.Millisecond) // sleep-ok: a span in which a cancel_child wrongly sent would be read
	equal(t, "b's and the fresh runner's lines", []int{len(lines(b)), len(lines(fresh))}, []int{2, 0})
}

func TestALineThatIsNotARunnersFrameTaintsTheRunner(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.take("ath_a", "exec_1")
	p.frame(h, runnerwire.CancelChild{ExecutionID: "exec_x"})
	if g := p.gone(h); g.Kind != GoneFailed || !strings.Contains(g.Err.Error(), "not_a_runner_frame") {
		t.Fatalf("the runner ended %+v", g)
	}
	p.left(h)

	h = p.take("ath_a", "exec_2")
	p.spawnOf(h).inject(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl, Data: []byte("not json\n")})
	if g := p.gone(h); g.Kind != GoneFailed || !strings.Contains(g.Err.Error(), "protocol") {
		t.Fatalf("the runner ended %+v", g)
	}
}

// The relay's abnormal end (a frame its codec refuses) fails the runner,
// which the pool taints and releases: never handed out again.
func TestARunnerWhoseRelayEndsAbnormallyIsTaintedAndReleased(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.attached("ath_a", "exec_1")
	p.assign(h, "ath_a", component(t, "echo.wasm"))
	p.spawnOf(h).inject(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamRelay, Data: []byte{0, 0, 0, 2, '[', ']'}})
	if g := p.gone(h); g.Kind != GoneFailed || !strings.Contains(g.Err.Error(), "relay") {
		t.Fatalf("the runner ended %+v", g)
	}
	p.left(h)
	if !strings.Contains(strings.Join(k.released(), ","), h.ID()+" 0") {
		t.Fatalf("the runner was not released: %v", k.released())
	}
}

func TestRetiringTheBusyRunnersEndsEachAndAnswersOnceTheyAreGoneKeepingTheFreshAndIdle(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k, func(o *PoolOptions) { o.retireBound = 100 * time.Millisecond })
	p.idle("ath_a", "exec_idle")
	a := p.take("ath_b", "exec_1")
	b := p.take("ath_c", "exec_2")
	p.fresh()
	p.waitCounts("fresh 1 idle 1 busy 2 tainted 0")
	p.waitUntil("every runner placed", func() bool {
		for _, r := range p.pool.Runners() {
			if !r.Placed {
				return false
			}
		}
		return true
	})
	ctx, cancel := context.WithTimeout(context.Background(), bounded)
	defer cancel()
	if err := p.pool.RetireBusy(ctx); err != nil {
		t.Fatal(err)
	}
	equal(t, "the counts", p.counts(), "fresh 1 idle 1 busy 0 tainted 0")
	released := strings.Join(k.released(), ",")
	for _, h := range []*Handle{a, b} {
		if !strings.Contains(released, h.ID()+" 0") {
			t.Fatalf("%v was not released: %v", h, released)
		}
		p.gone(h)
	}
	// Nothing busy: answered at once.
	if err := p.pool.RetireBusy(ctx); err != nil {
		t.Fatal(err)
	}

	// A runner released with a grace far past the bound is not due until
	// that grace has passed too; a witness released after it with a short
	// grace and held by its keeper is said unretired at its own deadline.
	graced := p.take("ath_d", "exec_3")
	p.spawnOf(graced)
	p.pool.Taint(graced.ID(), 60_000, "exec_3")
	witness := p.take("ath_e", "exec_4")
	p.spawnOf(witness)
	k.neverRetired(witness.ID(), func() {
		p.pool.Taint(witness.ID(), 50, "exec_4")
		if g := p.gone(witness); g.Kind != GoneUnretired {
			t.Fatalf("the witness ended %+v", g)
		}
	})
	equal(t, "what the graced runner told", p.told(graced), []string(nil))
	p.say(graced, "exit 0")
	p.left(graced)
	p.left(witness)
	for _, h := range []*Handle{a, b, graced} {
		if p.log.has("runner " + h.ID() + " was not retired") {
			t.Fatalf("%v was said unretired", h)
		}
	}
	if !p.log.has("runner " + witness.ID() + " was not retired by its keeper within the retirement bound") {
		t.Fatal("the witness was not said unretired")
	}
	p.waitCounts("fresh 1 idle 1 busy 0 tainted 0")
}

// unretiredLines is how many times the log said id unretired.
func (p *poolRig) unretiredLines(id string) int {
	n := 0
	for _, line := range p.log.all() {
		if strings.Contains(line, "runner "+id+" was not retired by its keeper within the retirement bound; held until it is") {
			n++
		}
	}
	return n
}

// heldFor says h stays the pool's, being ended, for all of d.
func (p *poolRig) heldFor(h *Handle, d time.Duration) {
	p.t.Helper()
	end := time.Now().Add(d)
	for time.Now().Before(end) {
		if s := p.state(h); s != "tainted" && s != "retiring" {
			p.t.Fatalf("the runner was %q before its keeper retired it", s)
		}
		time.Sleep(100 * time.Millisecond) // sleep-ok: nothing is awaited; the runner is read again a tenth of a second later
	}
}

func TestABusyRunnerItsKeeperHasNotRetiredIsSaidSoOnceAtTheBoundAndHeldUntilItIs(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k, func(o *PoolOptions) { o.retireBound = 200 * time.Millisecond })
	h := p.take("ath_a", "exec_1")
	p.spawnOf(h)
	k.neverRetired(h.ID(), func() {
		p.pool.Taint(h.ID(), 0, "exec_1")
		if g := p.gone(h); g.Kind != GoneUnretired {
			t.Fatalf("the runner ended %+v", g)
		}
		// Ten times the bound: still the pool's, and said once.
		p.heldFor(h, 2*time.Second)
		equal(t, "the lines, releases and counts", []any{p.unretiredLines(h.ID()), k.released(), p.counts()},
			[]any{1, []string{h.ID() + " 0"}, "fresh 1 idle 0 busy 0 tainted 1"})
	})
	p.left(h)
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 0")
}

func TestAnIdleRunnerItsKeeperHasNotRetiredAtItsTTLIsHeldPastTheBoundUntilItIs(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k, func(o *PoolOptions) {
		o.IdleTTL = 100 * time.Millisecond
		o.retireBound = 200 * time.Millisecond
	})
	h := p.take("ath_a", "exec_1")
	p.spawnOf(h)
	k.neverRetired(h.ID(), func() {
		p.complete(h, "exec_1", true)
		p.waitUntil("its release at its TTL", func() bool { return slicesEqual(k.released(), []string{h.ID() + " 0"}) })
		p.heldFor(h, 2*time.Second)
		equal(t, "the lines and counts", []any{p.unretiredLines(h.ID()), p.counts()}, []any{1, "fresh 1 idle 0 busy 0 tainted 1"})
	})
	p.left(h)
	equal(t, "what was told", p.told(h), []string{"complete"})
}

// panicOnce has the handle of the first runner the pool spawns panic at its
// event of kind, once; its id is the runner's.
func panicOnce(kind HandleEventKind, id *atomic.Value) func(*PoolOptions) {
	var spawned, panicked atomic.Bool
	return func(o *PoolOptions) {
		o.handle = func(ho *HandleOptions) {
			if !spawned.CompareAndSwap(false, true) {
				return
			}
			id.Store(ho.ID)
			owner := ho.Owner
			ho.Owner = func(e HandleEvent) {
				if e.Kind == kind && panicked.CompareAndSwap(false, true) {
					panic("the handle's own failure")
				}
				owner(e)
			}
		}
	}
}

// A handle that panics is told failed and released through its own end: the
// pool holds its runner, tainted, until the keeper's release, and spawns
// another ahead in its stead. (runner_pool_test "a runner whose handle dies
// is held, tainted, until its keeper's release reaches the pool as its
// heir": the Go handle recovers its own panic and releases its runner, so
// there is no heir.)
func TestARunnerWhoseHandlePanicsIsHeldTaintedUntilItsKeepersRelease(t *testing.T) {
	k := newPoolKeeper(t)
	k.holdAll = true
	var id atomic.Value
	p := startPool(t, k, panicOnce(RunnerReady, &id))
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 1")
	failed := id.Load().(string)
	var h *Handle
	for _, r := range p.pool.Runners() {
		if r.ID == failed {
			h = r.Handle
		}
	}
	p.heldFor(h, time.Second)
	if !p.log.has("runner " + failed + "'s handle failed") {
		t.Fatalf("the handle's failure was not logged: %v", p.log.all())
	}
	k.retireAll()
	p.left(h)
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 0")
}

// A runner taken while its place waits, whose handle panics as the keeper
// answers the place, drops the place, spawns nothing, is told gone and
// forgotten. (runner_pool_test "a runner whose handle dies while its place
// awaits the keeper is forgotten once the keeper says none of it started":
// the Go handle drops the place itself, so no fence is asked.)
func TestARunnerWhoseHandlePanicsAsItsPlaceIsAnsweredDropsThePlaceAndIsForgotten(t *testing.T) {
	k := newPoolKeeper(t)
	k.holdPlaces = true
	var id atomic.Value
	p := startPool(t, k, panicOnce(RunnerPlaced, &id))
	h := p.take("ath_a", "exec_1")
	equal(t, "the panicking runner", id.Load(), h.ID())
	p.waitUntil("its place held", func() bool { return slices.Contains(k.heldPlaces(), h.ID()) })
	k.answerPlace(h.ID(), nil)
	if g := p.gone(h); g.Kind != GoneFailed {
		t.Fatalf("the runner ended %+v", g)
	}
	p.left(h)
	_, held := k.placeOf(h.ID())
	equal(t, "its place, its drops, its spawns", []any{held, k.drops, len(k.spawned())}, []any{false, []string{h.ID()}, 0})
}

// runner_pool_test "a runner tainted while its place awaits the keeper's
// room gives the place up at once and is never said unretired": the place
// leaves the keeper's queue, read by its id.
func TestARunnerTaintedWhileItsPlaceAwaitsTheKeepersRoomGivesThePlaceUpAtOnce(t *testing.T) {
	k := newPoolKeeper(t)
	k.holdPlaces = true
	p := startPool(t, k, func(o *PoolOptions) { o.retireBound = 100 * time.Millisecond })
	h := p.take("ath_a", "exec_1")
	isHeld := func() bool {
		for _, id := range k.heldPlaces() {
			if id == h.ID() {
				return true
			}
		}
		return false
	}
	p.waitUntil("its place held", isHeld)
	p.pool.Taint(h.ID(), 0, "exec_1")
	p.waitUntil("its place out of the keeper's queue", func() bool { return !isHeld() })
	p.left(h)
	if g := p.gone(h); g.Kind != GoneReleased {
		t.Fatalf("the runner ended %+v", g)
	}
	time.Sleep(300 * time.Millisecond) // sleep-ok: thrice the retirement bound, in which the runner must not be said unretired
	equal(t, "its unretired lines, its spawns", []int{p.unretiredLines(h.ID()), len(k.spawned())}, []int{0, 0})
}

// The keeper's channel lost ends every runner: the busy one's owner is told.
func TestTheKeepersLossEndsEveryRunnerTheBusyOnesReportedGone(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	busy := p.take("ath_a", "exec_1")
	p.spawnOf(busy)
	p.waitCounts("fresh 1 idle 0 busy 1 tainted 0")
	fresh := p.fresh()
	k.lose()
	if g := p.gone(busy); g.Kind != GoneFailed || g.Err != keeperclient.ErrChannelLost {
		t.Fatalf("the busy runner ended %+v", g)
	}
	p.waitUntil("no runner busy", func() bool { return strings.Contains(p.counts(), "busy 0") })
	p.toldNothingMore(fresh, 100*time.Millisecond)
}
