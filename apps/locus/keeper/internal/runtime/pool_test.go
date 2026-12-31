// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
)

// The pool's accounting.

// The warm floor's runners are spawned at the pool's start, each presenting
// the pool's service and boot alone, in the keeper's runner pool, and the
// keeper's pool is asked its size once.
func TestThePoolSpawnsTheWarmFloorAtItsStartPresentingItsServiceAndBoot(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 0")
	p.fresh()
	spawned := k.spawned()
	equal(t, "the spawns", len(spawned), admission.FloorRunners)
	s := spawned[0]
	equal(t, "the spawn", s, protocol.Request{Place: s.Place, Pool: RunnerPool, Argv: poolRunner(""),
		Env: RunnerEnvironment(s.Place, testService, testBoot), Control: true})
	if !strings.HasPrefix(s.Place, "runner_") {
		t.Fatalf("the runner's id is %s", s.Place)
	}
	equal(t, "the pool's asks", k.poolAsks, 1)
}

// The pool's uids are the keeper's runner pool's size, asked once: with two,
// two busy runners leave none to spawn ahead; and a keeper that refuses the
// ask starts no pool.
func TestThePoolsUidsAreTheKeepersRunnerPoolAskedOnce(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 2
	p := startPool(t, k)
	p.take("ath_a", "exec_a")
	p.take("ath_b", "exec_b")
	p.waitCounts("fresh 0 idle 0 busy 2 tainted 0")
	// A runner still spawning counts busy: its spawn is waited for.
	p.waitUntil("the keeper's second spawn", func() bool { return len(k.spawned()) >= 2 })
	_ = p.status()
	equal(t, "the spawns and asks", []int{len(k.spawned()), k.poolAsks}, []int{2, 1})

	refusing := newPoolKeeper(t)
	refusing.refusePool = &keeperclient.Refusal{Code: protocol.CodeUnknownPool}
	_, err := StartPool(context.Background(), PoolOptions{Keeper: refusing, Log: &testLog{}})
	var refusal *keeperclient.Refusal
	if !errors.As(err, &refusal) || refusal.Code != protocol.CodeUnknownPool {
		t.Fatalf("the pool started past a refused ask: %v", err)
	}
	equal(t, "what the refused pool spawned", len(refusing.spawned()), 0)
}

func TestATakeGetsAnIdleRunnerOfItsAthanorFirstAFreshOneOtherwiseAndRefills(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 0")
	h := p.take("ath_a", "exec_1")
	p.waitCounts("fresh 1 idle 0 busy 1 tainted 0")
	p.complete(h, "exec_1", true)
	p.waitCounts("fresh 1 idle 1 busy 0 tainted 0")

	// The same athanor gets the idle runner back; another gets a fresh one.
	if again := p.take("ath_a", "exec_2"); again != h {
		t.Fatalf("ath_a's next take got %v, not its idle runner %v", again, h)
	}
	p.complete(h, "exec_2", true)
	p.waitCounts("fresh 1 idle 1 busy 0 tainted 0")
	if other := p.take("ath_b", "exec_3"); other == h {
		t.Fatal("another athanor's take got ath_a's idle runner")
	}
	p.waitCounts("fresh 1 idle 1 busy 1 tainted 0")
}

func TestARunnersPlaceIsWarmUntilItsWorkRunForItsAthanorWarmAgainAtACleanEndRunAtItsReuseAndFreedAtItsRelease(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.take("ath_a", "exec_1")
	p.spawnOf(h)
	fresh, _ := k.placeOf(h.ID())
	root := p.assign(h, "ath_a", reagent(t, "echo.wasm"))
	taken, _ := k.placeOf(h.ID())
	p.complete(h, root, true)
	atRest, _ := k.placeOf(h.ID())
	p.waitUntil("the runner idle", func() bool { return p.state(h) == "idle" })
	if again := p.take("ath_a", "exec_2"); again != h {
		t.Fatal("the athanor's next take got another runner")
	}
	p.assign(h, "ath_a", reagent(t, "echo.wasm"))
	reused, _ := k.placeOf(h.ID())
	p.pool.Taint(h.ID(), 0, "exec_2")
	p.gone(h)
	p.left(h)
	_, kept := k.placeOf(h.ID())
	equal(t, "the place's kinds", []any{fresh, taken, atRest, reused, kept},
		[]any{"warm", "run " + p.host.ID("ath_a"), "warm " + p.host.ID("ath_a"), "run " + p.host.ID("ath_a"), false})
}

// A clean completion whose place the keeper does not make warm again ends its
// runner in the move the pool hears it: a take asked right after it never
// gets that runner.
func TestACleanCompletionWhosePlaceIsNotWarmAgainEndsItsRunnerAsThePoolHearsIt(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.take("ath_a", "exec_1")
	root := p.assign(h, "ath_a", reagent(t, "echo.wasm"))
	k.set(func(k *poolKeeper) { k.refuseWarm = true })
	p.frame(h, runnerwire.Complete{ExecutionID: root, Clean: true})
	label := p.ask("ath_a", "exec_2", soon())
	other, err := p.answer(label)
	if err != nil || other == h {
		t.Fatalf("the take right after the completion got %v (%v)", other, err)
	}
	p.until(of(h, PoolComplete), "the completion")
	p.left(h)
	equal(t, "what the pool told of the runner", p.told(h), []string{"complete"})
}

// An assign the keeper refuses sends the runner none of its work, and its
// caller hears the refusal; the place stays as it was.
func TestARefusedAssignSendsTheRunnerNoneOfItsWork(t *testing.T) {
	// The record's folder is made first, so it is removed last: after the
	// launcher has ended every runner writing to it.
	record := filepath.Join(t.TempDir(), "lines")
	k := newPoolKeeper(t)
	p := startPool(t, k, func(o *PoolOptions) { o.Command = poolRunner(record) })
	h := p.attached("family@example", "exec_1")
	k.set(func(k *poolKeeper) { k.refuseRun = true })
	w, _ := p.work("family@example", reagent(t, "echo.wasm"))
	var unsent *Unsent
	if err := h.Assign(w); !errors.As(err, &unsent) || unsent.Reason != "assign: unknown_place" {
		t.Fatalf("the assign answered %v", err)
	}
	time.Sleep(100 * time.Millisecond) // sleep-ok: a span in which a line wrongly written would be read
	data, _ := os.ReadFile(record)
	place, _ := k.placeOf(h.ID())
	equal(t, "what the runner read and its place", []string{string(data), place}, []string{"", "warm"})
}

// The spawn hears the owner's word for a runner's control bytes once the
// handle read them, and for its relay bytes once its relay read them.
func TestARunnersControlBytesAreTakenOnceHandledAndItsRelayBytesOnceItsRelayReadThem(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.attached("ath_a", "exec_1")
	root := p.assign(h, "ath_a", reagent(t, "echo.wasm"))
	ps := p.spawnOf(h)
	before := ps.taken()
	p.complete(h, root, true)
	p.waitUntil("the line taken", func() bool { return ps.taken() == before+1 })
	ps.inject(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamRelay, Data: []byte{0, 0, 0, 2, '[', ']'}})
	p.waitUntil("the relay's bytes taken", func() bool { return ps.taken() == before+2 })
}

// A runner the keeper refuses to spawn leaves no place and leaves the pool,
// and a runner whose handle dies before it spawns leaves no place.
func TestARunnerRefusedOrWhoseHandleDiesBeforeItSpawnsLeavesNoPlace(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: "capacity"}
	p := startPool(t, k)
	p.waitUntil("the keeper's refusal heard", func() bool { return p.status().Refusal != nil })
	equal(t, "the places, the runners", []any{k.placeIDs(), len(p.pool.Runners())}, []any{[]string(nil), 0})

	dying := newPoolKeeper(t)
	dying.holdPlaces = true
	panicked := atomic.Bool{}
	d := startPool(t, dying, func(o *PoolOptions) {
		o.handle = func(ho *HandleOptions) {
			owner := ho.Owner
			ho.Owner = func(e HandleEvent) {
				if e.Kind == RunnerPlaced && panicked.CompareAndSwap(false, true) {
					panic("the handle dies before its spawn")
				}
				owner(e)
			}
		}
	})
	d.waitUntil("the floor's place held", func() bool { return len(dying.heldPlaces()) == 1 })
	id := dying.heldPlaces()[0]
	dying.answerPlace(id, nil)
	d.waitUntil("the dead handle's runner forgotten", func() bool {
		for _, r := range d.pool.Runners() {
			if r.ID == id {
				return false
			}
		}
		return true
	})
	_, held := dying.placeOf(id)
	equal(t, "the dead handle's place kept, its drops", []any{held, dying.drops}, []any{false, []string{id}})
	for _, s := range dying.spawned() {
		if s.Place == id {
			t.Fatal("the dead handle's runner was spawned")
		}
	}
}

func TestAnIdleRunnerIsRetiredAtItsTTLAndThePoolRefills(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k, func(o *PoolOptions) { o.IdleTTL = 100 * time.Millisecond })
	h := p.idle("ath_a", "exec_1")
	p.left(h)
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 0")
	equal(t, "the releases", k.released(), []string{h.ID() + " 0"})
}

// A kept runner outlives 30 seconds, serves its athanor, and is released at
// its idle time, read on the pool's clock: a timer of an earlier keeping
// ends nothing.
func TestAKeptRunnerOutlivesThirtySecondsServesItsAthanorAndIsReleasedAtTheLongLimit(t *testing.T) {
	k := newPoolKeeper(t)
	var clock atomic.Int64
	p := startPool(t, k, scriptedClock(&clock))
	h := p.idle("ath_a", "exec_1")

	clock.Store(30_001)
	p.idleDue(h)
	equal(t, "its state at 30 s", p.state(h), "idle")
	if again := p.take("ath_a", "exec_2"); again != h {
		t.Fatal("its athanor's next take got another runner")
	}
	p.complete(h, "exec_2", true)
	p.waitUntil("the runner idle again", func() bool { return p.state(h) == "idle" })

	// Kept again at 30 001: a millisecond short of 15 minutes since it stays.
	clock.Store(900_000)
	p.idleDue(h)
	clock.Store(930_000)
	p.idleDue(h)
	equal(t, "its state and releases short of its limit", []any{p.state(h), k.released()}, []any{"idle", []string(nil)})

	clock.Store(930_001)
	p.idleDue(h)
	p.left(h)
	equal(t, "the releases", k.released(), []string{h.ID() + " 0"})
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 0")
}

// The clock is read before the idle timer is armed, so a pool that reads it
// late at the keeping still ends the runner at its limit.
func TestAKeptRunnersOneTimerEndsItAtItsLimitThoughThePoolReadsItsClockLate(t *testing.T) {
	k := newPoolKeeper(t)
	var readings atomic.Int64
	p := startPool(t, k, func(o *PoolOptions) {
		o.IdleTTL = 200 * time.Millisecond
		o.clock = func() time.Time {
			if readings.Add(1) == 1 {
				time.Sleep(5 * time.Millisecond) // sleep-ok: the pool descheduled for 5 ms at the keeping
			}
			return time.Now()
		}
	})
	h := p.idle("ath_a", "exec_1")
	p.left(h)
	equal(t, "the releases", k.released(), []string{h.ID() + " 0"})
}

// The bound of a runner is the keeper's answer to its place, which its
// handle tells, and no spawn names one: the status's bound is the one the
// keeper last placed a runner with.
func TestTheStatusBoundIsTheKeepersAnswerToARunnersPlace(t *testing.T) {
	k := newPoolKeeper(t)
	k.memory = 402_653_184
	p := startPool(t, k)
	p.fresh()
	st := p.status()
	equal(t, "the status", st, PoolStatus{Runners: map[string]uint64{"fresh": 1, "idle": 0, "busy": 0, "tainted": 0}, MemoryBytes: 402_653_184})
	if s := k.spawned()[0]; s.Rlimits != nil {
		t.Fatalf("the spawn named a bound: %v", s.Rlimits)
	}
}

// kept are runners kept idle for athanors, in that order, on the scripted
// clock, the floor's fresh runner beside them.
func (p *poolRig) kept(clock *atomic.Int64, athanors ...string) []*Handle {
	var out []*Handle
	for i, athanor := range athanors {
		clock.Store(int64(i + 1))
		out = append(out, p.idle(athanor, "exec_"+athanor))
	}
	return out
}

// waiting says a take for execution waits on a runner of the pool's.
func (p *poolRig) waiting(execution string) bool {
	for _, r := range p.pool.Runners() {
		if r.Waited == execution {
			return true
		}
	}
	return false
}

// With every uid held by kept runners no warm runner stands and none gives way
// for one: a new athanor's start takes the oldest kept runner's uid, waits for
// its retirement and its own spawn, and no floor follows.
func TestWithEveryUidHeldByKeptRunnersANewAthanorsStartTakesTheOldestKeptRunnersUidAndNoneGivesWayForTheFloor(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 3
	var clock atomic.Int64
	p := startPool(t, k, scriptedClock(&clock))
	kept := p.kept(&clock, "ath_a", "ath_b")
	a, b := kept[0], kept[1]
	p.waitCounts("fresh 1 idle 2 busy 0 tainted 0")
	p.fresh()
	equal(t, "the spawns", len(k.spawned()), 3)

	var label any
	var c *Handle
	k.neverRetired(a.ID(), func() {
		// The floor's runner taken, every uid is held: no kept runner gives
		// way for the floor.
		c = p.take("ath_c", "exec_c")
		p.waitCounts("fresh 0 idle 2 busy 1 tainted 0")
		equal(t, "the releases and spawns once the floor's runner is taken", []any{k.released(), len(k.spawned())}, []any{[]string(nil), 3})
		// ath_d's start takes ath_a's uid, the oldest kept, and waits for it.
		label = p.ask("ath_d", "exec_d", soon())
		p.waitUntil("ath_a's release", func() bool { return slicesEqual(k.released(), []string{a.ID() + " 0"}) })
		p.waitUntil("ath_d's wait", func() bool { return p.waiting("exec_d") })
		equal(t, "the spawns and ath_b's state", []any{len(k.spawned()), p.state(b)}, []any{3, "idle"})
	})
	d, err := p.answer(label)
	if err != nil || d == a || d == b || d == c {
		t.Fatalf("ath_d's start got %v (%v)", d, err)
	}
	p.left(a)
	p.spawnOf(d)
	p.waitCounts("fresh 0 idle 1 busy 2 tainted 0")
	equal(t, "the releases, ath_b's state, the spawns", []any{k.released(), p.state(b), len(k.spawned())},
		[]any{[]string{a.ID() + " 0"}, "idle", 4})
}

func slicesEqual(a, b []string) bool { return strings.Join(a, "\n") == strings.Join(b, "\n") }

// The floor's refill takes only a free uid: with every uid held it releases no
// kept runner, and the floor stands again once a uid frees.
func TestTheFloorsRefillTakesOnlyAFreeUidAndStandsAgainWhenOneFrees(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 4
	var clock atomic.Int64
	p := startPool(t, k, scriptedClock(&clock))
	kept := p.kept(&clock, "ath_a", "ath_b", "ath_c")
	a, b, c := kept[0], kept[1], kept[2]
	p.waitCounts("fresh 1 idle 3 busy 0 tainted 0")
	// The floor's runner attached, its spawn has reached the keeper.
	p.fresh()
	p.take("ath_d", "exec_d")
	p.waitCounts("fresh 0 idle 3 busy 1 tainted 0")
	equal(t, "the states, releases and spawns", []any{p.state(a), p.state(b), p.state(c), k.released(), len(k.spawned())},
		[]any{"idle", "idle", "idle", []string(nil), 4})
	// ath_a's runner past its idle time frees its uid: the floor stands on it.
	clock.Store(int64(16 * time.Minute / time.Millisecond))
	p.idleDue(a)
	p.left(a)
	p.fresh()
	p.waitCounts("fresh 1 idle 2 busy 1 tainted 0")
	equal(t, "the releases and spawns", []any{k.released(), len(k.spawned())}, []any{[]string{a.ID() + " 0"}, 5})
}

func TestWithEveryUidAtWorkARunnerThatEndsCleanlyIsKeptForItsAthanorAndNoFloorTakesItsUid(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 3
	p := startPool(t, k)
	first := p.take("ath_1", "exec_1")
	second := p.take("ath_2", "exec_2")
	third := p.take("ath_3", "exec_3")
	p.waitCounts("fresh 0 idle 0 busy 3 tainted 0")
	// One ends cleanly: kept for its athanor, which takes it back; no fresh
	// runner is made on its uid.
	p.complete(first, "exec_1", true)
	p.waitCounts("fresh 0 idle 1 busy 2 tainted 0")
	if again := p.take("ath_1", "exec_1b"); again != first {
		t.Fatalf("ath_1's next take got %v, not its kept runner %v", again, first)
	}
	// Taken busy, a runner may still be placing: its spawn is awaited.
	p.spawnOf(second)
	p.spawnOf(third)
	equal(t, "the releases and spawns", []any{k.released(), len(k.spawned())}, []any{[]string(nil), 3})
}

// A new athanor's start takes the oldest kept runner's uid and no other: a
// runner kept while it waits stays kept, and so does every other.
func TestANewAthanorsStartTakesOnlyTheOldestKeptRunnersUidAndARunnerKeptMeanwhileStays(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 4
	var clock atomic.Int64
	p := startPool(t, k, scriptedClock(&clock))
	kept := p.kept(&clock, "ath_x", "ath_y")
	x, y := kept[0], kept[1]
	b := p.take("ath_b", "exec_b")
	p.waitCounts("fresh 1 idle 2 busy 1 tainted 0")
	p.take("ath_d", "exec_d")
	p.waitCounts("fresh 0 idle 2 busy 2 tainted 0")
	var label any
	k.neverRetired(x.ID(), func() {
		label = p.ask("ath_e", "exec_e", soon())
		p.waitUntil("ath_x's release", func() bool { return len(k.released()) == 1 })
		p.waitUntil("ath_e's wait", func() bool { return p.waiting("exec_e") })
		// ath_b's runner ends cleanly and is kept: no floor takes a uid,
		// and ath_y's stays kept.
		clock.Store(3)
		p.complete(b, "exec_b", true)
		p.waitUntil("ath_b's runner kept", func() bool { return p.state(b) == "idle" })
		equal(t, "the releases and ath_y's state", []any{k.released(), p.state(y)}, []any{[]string{x.ID() + " 0"}, "idle"})
	})
	if _, err := p.answer(label); err != nil {
		t.Fatalf("ath_e's start answered %v", err)
	}
	p.left(x)
	p.waitCounts("fresh 0 idle 2 busy 2 tainted 0")
	equal(t, "the states of ath_b's and ath_y's runners", []any{p.state(b), p.state(y)}, []any{"idle", "idle"})
}

func TestAStartWithdrawnOrPastItsDeadlineWhileItWaitsForAUidLeavesNothingOfIt(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 3
	var clock atomic.Int64
	p := startPool(t, k, scriptedClock(&clock))
	kept := p.kept(&clock, "ath_a", "ath_b")
	a, b := kept[0], kept[1]
	k.neverRetired(a.ID(), func() {
		// The floor's runner taken, ath_d's start takes ath_a's uid, the
		// oldest kept, and waits for it.
		p.take("ath_c", "exec_c")
		killed := p.ask("ath_d", "exec_d", soon())
		p.waitUntil("ath_a's release", func() bool { return len(k.released()) == 1 })
		p.waitUntil("ath_d's wait", func() bool { return p.waiting("exec_d") })
		p.pool.Withdraw("exec_d")
		if _, err := p.answer(killed); !errors.Is(err, ErrWithdrawn) {
			t.Fatalf("the withdrawn start answered %v", err)
		}
		if _, err := p.answer(p.ask("ath_e", "exec_e", time.Now().Add(200*time.Millisecond))); !errors.Is(err, ErrPastDeadline) {
			t.Fatalf("the start past its deadline answered %v", err)
		}
		equal(t, "the waits, the states, the spawns", []any{p.waiting("exec_d") || p.waiting("exec_e"), p.state(a), p.state(b), len(k.spawned())},
			[]any{false, "retiring", "idle", 3})
	})
	// Its release goes to the refill alone.
	p.left(a)
	p.waitCounts("fresh 1 idle 1 busy 1 tainted 0")
	equal(t, "the releases, ath_b, the spawns", []any{k.released(), p.state(b), len(k.spawned())},
		[]any{[]string{a.ID() + " 0"}, "idle", 4})
}

// A start that waits for the uid of a runner whose spawn the keeper then
// refuses is answered: the refusal frees the uid.
func TestAStartWaitingForTheUidOfARunnerWhoseSpawnTheKeeperThenRefusesIsAnswered(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 2
	k.holdPlaces = true
	p := startPool(t, k)
	x := p.take("ath_x", "exec_x")
	p.waitUntil("both places held", func() bool { return len(k.heldPlaces()) == 2 })
	p.take("ath_y", "exec_y")
	equal(t, "the counts", p.counts(), "fresh 0 idle 0 busy 2 tainted 0")

	// x is placed, and its spawn's refusal waits for the test.
	gate := make(chan struct{})
	k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: "capacity", gate: gate} })
	k.answerPlace(x.ID(), nil)
	p.waitUntil("x placed", func() bool { r, _ := p.runner(x); return r.Placed })
	// Its start is killed: x is being ended, and another athanor's start
	// waits for its uid.
	p.pool.Taint(x.ID(), 0, "exec_x")
	z := p.ask("ath_z", "exec_z", time.Now().Add(time.Second))
	p.waitUntil("ath_z's wait", func() bool { return p.waiting("exec_z") })
	close(gate)
	refusal := p.gone(x)
	if refusal.Kind != GoneRefused || refusal.Refusal.Reason != "capacity" {
		t.Fatalf("x ended %+v", refusal)
	}
	// Answered, by its deadline at the latest: the take is not lost with x.
	p.answer(z)
}

// A start that waits for the uid of a runner whose place's refusal for room
// crosses its kill is answered.
func TestAStartWaitingForTheUidOfARunnerWhoseRefusalForRoomCrossesItsKillIsAnswered(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 2
	k.holdPlaces = true
	k.answerAfterCancel = true
	p := startPool(t, k)
	x := p.take("ath_x", "exec_x")
	p.waitUntil("both places held", func() bool { return len(k.heldPlaces()) == 2 })
	p.take("ath_y", "exec_y")
	p.pool.Taint(x.ID(), 0, "exec_x")
	z := p.ask("ath_z", "exec_z", time.Now().Add(time.Second))
	p.waitUntil("ath_z's wait", func() bool { return p.waiting("exec_z") })
	k.answerPlace(x.ID(), &keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: &protocol.Held{Need: 1}})
	p.left(x)
	// Answered, by its deadline at the latest: the take is not lost with x.
	p.answer(z)
}

// With every uid held by runners at work no runner gives way, and a take
// more is answered at once with the keeper's refusal of a spawn for want of
// a uid: the keeper is asked no spawn past its uids, and the pool remembers
// no refusal of the keeper's.
func TestWithEveryUidHeldByRunnersAtWorkNoRunnerGivesWayAndATakeMoreIsRefusedForCapacityAtOnce(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 2
	p := startPool(t, k)
	a := p.take("ath_a", "exec_a")
	p.waitCounts("fresh 1 idle 0 busy 1 tainted 0")
	b := p.take("ath_b", "exec_b")
	p.spawnOf(b)
	equal(t, "the counts", p.counts(), "fresh 0 idle 0 busy 2 tainted 0")
	h, err := p.answer(p.ask("ath_c", "exec_c", soon()))
	var refused *KeeperRefused
	if h != nil || !errors.As(err, &refused) || refused.Refusal.Reason != protocol.CodeCapacity ||
		refused.Refusal.Message != "cyfr-locus refused to start a runner (capacity)" || refused.Refusal.Held != nil {
		t.Fatalf("the third take was answered %v (%v)", h, err)
	}
	equal(t, "the releases, states, spawns and refusal",
		[]any{k.released(), p.state(a), p.state(b), len(k.spawned()), p.refusing()},
		[]any{[]string(nil), "busy", "busy", 2, false})
}

// giveWay is the keeper's ask that h give way, and waits until the pool has
// heard it.
func (p *poolRig) giveWay(h *Handle) {
	p.spawnOf(h).inject(keeperclient.Event{Kind: keeperclient.EventGiveWay})
}

func TestAGiveWayEndsExactlyTheIdleRunnerItNames(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	idle := p.idle("ath_a", "exec_1")
	busy := p.take("ath_b", "exec_2")
	p.assign(busy, "ath_b", reagent(t, "echo.wasm"))
	fresh := p.fresh()
	p.waitCounts("fresh 1 idle 1 busy 1 tainted 0")

	p.giveWay(busy)
	p.giveWay(idle)
	p.left(idle)

	// One idle the keeper names after a take of it: the take has it, and the
	// ask ends nothing.
	taken := p.idle("ath_c", "exec_3")
	if again := p.take("ath_c", "exec_4"); again != taken {
		t.Fatal("ath_c's take got another runner")
	}
	p.giveWay(taken)
	p.giveWay(fresh)
	_ = p.status()
	time.Sleep(100 * time.Millisecond) // sleep-ok: a span in which an ask wrongly heard would release a runner
	equal(t, "the releases and counts", []any{k.released(), p.counts()},
		[]any{[]string{idle.ID() + " 0"}, "fresh 1 idle 0 busy 2 tainted 0"})
}

func TestAGiveWayNeverTakesTheFloorsOneFreshRunnerAndARunnerThatTurnedOneDownGoesAtTheNextOnceIdle(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	busy := p.take("ath_a", "exec_1")
	fresh := p.fresh()
	p.giveWay(fresh)
	p.giveWay(busy)
	_ = p.status()
	time.Sleep(100 * time.Millisecond) // sleep-ok: a span in which an ask wrongly heard would release a runner
	equal(t, "the releases", k.released(), []string(nil))

	p.complete(busy, "exec_1", true)
	p.waitCounts("fresh 1 idle 1 busy 0 tainted 0")
	p.giveWay(busy)
	p.giveWay(busy)
	p.left(busy)
	equal(t, "the releases and counts", []any{k.released(), p.counts()},
		[]any{[]string{busy.ID() + " 0"}, "fresh 1 idle 0 busy 0 tainted 0"})
	if _, held := p.runner(fresh); !held {
		t.Fatal("the floor's runner left")
	}
}

// The service may ask to end a runner after the pool handed it out again: the
// ask names the execution it was for.
func TestATaintNamingAnExecutionItsRunnerHasCompletedOrAnotherThanItRunsEndsNothing(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	h := p.idle("ath_a", "exec_1")
	p.pool.Taint(h.ID(), 0, "exec_1")
	if again := p.take("ath_a", "exec_2"); again != h {
		t.Fatal("ath_a's take got another runner")
	}
	p.pool.Taint(h.ID(), 0, "exec_1")
	r, _ := p.runner(h)
	equal(t, "the runner's state and execution, the releases", []any{r.State, r.ExecutionID, k.released()}, []any{"busy", "exec_2", []string(nil)})
	p.pool.Taint(h.ID(), 0, "exec_2")
	p.waitUntil("its release", func() bool { return slicesEqual(k.released(), []string{h.ID() + " 0"}) })
}

func TestAnUncleanCompletionAnExitAndAKillTaintTheRunnerWhichIsReleasedAndGone(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	unclean := p.take("ath_a", "exec_1")
	p.complete(unclean, "exec_1", false)
	p.left(unclean)

	exited := p.take("ath_a", "exec_2")
	p.frame(exited, runnerwire.Exit{Runner: exited.ID(), Open: []string{"att_2", "att_child"}})
	exit := p.until(of(exited, PoolExit), "the exit").Message.(runnerwire.Exit)
	equal(t, "the exit", exit, runnerwire.Exit{Runner: exited.ID(), Open: []string{"att_2", "att_child"}})
	p.left(exited)

	killed := p.take("ath_a", "exec_3")
	p.spawnOf(killed)
	p.pool.Taint(killed.ID(), 250, "exec_3")
	p.waitUntil("its release", func() bool { return strings.Contains(strings.Join(k.released(), ","), killed.ID()+" 250") })
	p.gone(killed)
	p.left(killed)
	for _, h := range []*Handle{unclean, exited} {
		if !strings.Contains(strings.Join(k.released(), ","), h.ID()+" 0") {
			t.Fatalf("%v was not released: %v", h, k.released())
		}
	}
}

// A take that names no athanor is refused at once: the pool keys reuse on a
// take's athanor, and an empty one would be one key for every caller that
// names none. Nothing is spawned or given for it.
func TestATakeNamingNoAthanorIsRefused(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	p.fresh()
	if h, err := p.answer(p.ask("", "exec_1", soon())); h != nil || !errors.Is(err, ErrNoAthanor) {
		t.Fatalf("a take naming no athanor answered %v (%v)", h, err)
	}
	equal(t, "the counts and spawns", []any{p.counts(), len(k.spawned())}, []any{"fresh 1 idle 0 busy 0 tainted 0", 1})
}

// Two takes that find every uid held, the one runner being ended waited on
// by the first: the second never takes the first's wait, and is refused for
// want of a uid at once; each is answered. (Round one of the review, its
// M4: without the guard the first is never answered.)
func TestASecondTakeWaitingForAUidLeavesTheFirstsWaitAndBothAreAnswered(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 2
	var clock atomic.Int64
	p := startPool(t, k, scriptedClock(&clock))
	a := p.idle("ath_a", "exec_a")
	p.fresh()
	k.neverRetired(a.ID(), func() {
		// The floor's runner taken, every uid held: the first take has
		// ath_a's kept runner give way for its uid, held being ended.
		p.take("ath_b", "exec_b")
		first := p.ask("ath_c", "exec_c", time.Now().Add(time.Second))
		p.waitUntil("ath_a's release", func() bool { return slicesEqual(k.released(), []string{a.ID() + " 0"}) })
		p.waitUntil("the first take's wait", func() bool { return p.waiting("exec_c") })
		second := p.ask("ath_d", "exec_d", time.Now().Add(time.Second))
		h, err := p.answer(second)
		var refused *KeeperRefused
		if h != nil || !errors.As(err, &refused) || refused.Refusal.Reason != protocol.CodeCapacity {
			t.Fatalf("the second take was answered %v (%v)", h, err)
		}
		_, _ = p.answer(first)
	})
}

// As many athanors as the pool has uids, each running again and again, keep
// their own runners: the warm floor's refill takes no kept runner's uid, so a
// runner is spawned once for each athanor and never again.
func TestAsManyAthanorsAsUidsEachRunningAgainKeepTheirRunnersAndNoneIsSpawnedAgain(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 4
	p := startPool(t, k)
	athanors := []string{"ath_1", "ath_2", "ath_3", "ath_4"}
	own := map[string]*Handle{}
	for round := range 6 {
		for _, athanor := range athanors {
			execution := fmt.Sprintf("exec_%s_%d", athanor, round)
			h := p.take(athanor, execution)
			if before, ok := own[athanor]; ok && h != before {
				t.Errorf("round %d: %s's take got another runner than its own", round, athanor)
			}
			own[athanor] = h
			p.complete(h, execution, true)
			_ = p.status()
		}
	}
	equal(t, "the spawns asked for 4 athanors running 6 times each on 4 uids", len(k.spawned()), 4)
}
