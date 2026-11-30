// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
)

// A keeper that refuses runners.

// refusedWith says err is the keeper's refusal of a take's own runner, code.
func refusedWith(t *testing.T, err error, code string) {
	t.Helper()
	var refused *KeeperRefused
	if !errors.As(err, &refused) || refused.Refusal.Reason != code {
		t.Fatalf("the take answered %v; want the keeper's refusal %s", err, code)
	}
}

func (p *poolRig) refusing() bool { return p.pool.Status().Refusal != nil }

func TestAStartAfterTheKeeperFreedItsUidsIsGivenItsRunnerOnceItAttaches(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: "capacity"}
	p := startPool(t, k)
	p.waitUntil("the refusal", p.refusing)
	k.set(func(k *poolKeeper) { k.refuseSpawn = nil })
	h := p.take("ath_a", "exec_1")
	p.spawnOf(h)
	p.waitUntil("its runner busy", func() bool { return p.state(h) == "busy" && p.pool.Status().Runners["busy"] == 1 })
	p.toldNothingMore(h, 100*time.Millisecond)
}

func TestAStartDuringALastingLackIsRefusedWithItsOwnSpawnsReasonAndLeavesNoRun(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: "capacity"}
	p := startPool(t, k)
	p.waitUntil("the refusal", p.refusing)
	k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: "memory_unavailable"} })
	_, err := p.answer(p.ask("ath_a", "exec_1", soon()))
	refusedWith(t, err, "memory_unavailable")
	_ = p.pool.Status()
	p.collect()
	for _, e := range p.all {
		if e.Kind != PoolTaken {
			t.Fatalf("the pool told %v", e)
		}
	}
	equal(t, "the counts", p.counts(), "fresh 0 idle 0 busy 0 tainted 0")
}

func TestAStartAfterAReleaseEndsTheRefusalIsAnsweredAtOnceItsRunnerStillSpawning(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	busy := p.attachedAfter(func() { k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: "capacity"} }) }, "ath_a", "exec_1")
	p.waitUntil("the refusal", p.refusing)
	// The release ends the refusal; the runner the pool then spawns never
	// attaches, its place left unanswered.
	k.set(func(k *poolKeeper) { k.refuseSpawn, k.holdPlaces = nil, true })
	p.say(busy, "exit 0")
	p.waitUntil("the refusal's end", func() bool { return !p.refusing() })
	asked := time.Now()
	p.take("ath_b", "exec_2")
	if waited := time.Since(asked); waited >= time.Second {
		t.Fatalf("the take waited %v", waited)
	}
}

// A refill's timer that a release left behind is not the pool's current
// one, and spawns nothing early.
func TestABackoffAReleaseCutShortLeavesNoTimerBehindToSpawnEarly(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	busy := p.attachedAfter(func() {
		k.set(func(k *poolKeeper) {
			k.refuseSpawn = &spawnRefusal{code: "capacity"}
			k.holdPlaces = true
		})
	}, "ath_a", "exec_1")
	refillAt := func() int {
		reply := make(chan int, 1)
		p.pool.box.Put(poolMsg{control: func(s *poolState) { reply <- s.refillAt }})
		return <-reply
	}
	// The refill behind the take waits for its place; refused, the pool
	// backs off on a timer.
	p.waitUntil("the refill's place", func() bool { return len(k.heldPlaces()) == 1 })
	k.answerPlace(k.heldPlaces()[0], nil)
	p.waitUntil("the refusal", p.refusing)
	stale := refillAt()
	if stale == 0 {
		t.Fatal("no backoff was scheduled")
	}
	// The release ends the refusal and refills at once; that runner too is
	// refused, on a timer of its own.
	p.say(busy, "exit 0")
	p.waitUntil("the next refill's place", func() bool { return len(k.heldPlaces()) == 1 })
	k.answerPlace(k.heldPlaces()[0], nil)
	p.waitUntil("the refusal again", p.refusing)
	current := refillAt()
	if current == 0 || current == stale {
		t.Fatalf("the backoff's timer is %d, the stale one %d", current, stale)
	}
	spawned := len(k.spawned())
	p.pool.box.Put(poolMsg{timer: &poolTimer{kind: refillDue, seq: stale}})
	equal(t, "the timer, the runners, the spawns", []any{refillAt(), len(p.pool.Runners()), len(k.spawned())},
		[]any{current, 0, spawned})
}

func TestAReleaseEndsThePoolsRefusalAndItSpawnsAheadAtOnceBeforeItsWait(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	busy := p.attachedAfter(func() { k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: "capacity"} }) }, "ath_a", "exec_1")
	// Each try refused, until the pool's wait is seconds long.
	p.waitUntil("three tries", func() bool { return k.refused() >= 3 })
	k.set(func(k *poolKeeper) { k.refuseSpawn = nil })
	before := len(k.spawned())
	p.say(busy, "exit 0")
	deadline := time.Now().Add(2 * time.Second)
	p.waitUntil("a spawn ahead on the release", func() bool { return len(k.spawned()) > before })
	if time.Now().After(deadline) {
		t.Fatal("the pool spawned ahead only past its wait")
	}
	p.waitUntil("the refusal's end", func() bool { return !p.refusing() })
}

func TestStartsInARowDuringALastingRefusalAreRefusedHoldingOneRefusedRunnerEachNoneOnceReleased(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: "exec_failed", made: true}
	p := startPool(t, k)
	p.waitUntil("the refusal", p.refusing)
	for _, execution := range []string{"exec_1", "exec_2", "exec_3", "exec_4"} {
		_, err := p.answer(p.ask("ath_a", execution, soon()))
		refusedWith(t, err, "exec_failed")
	}
	p.waitCounts("fresh 0 idle 0 busy 0 tainted 5")
	equal(t, "the keeper's refusals", k.refused(), 5)
	p.collect()
	for _, e := range p.all {
		if e.Kind != PoolTaken {
			t.Fatalf("the pool told %v", e)
		}
	}
	k.set(func(k *poolKeeper) { k.refuseSpawn = nil })
	k.releaseMade()
	p.waitUntil("every refused runner gone", func() bool {
		for _, r := range p.pool.Runners() {
			if r.State == "refused" {
				return false
			}
		}
		return true
	})
}

func TestAKeeperThatRefusesRunnersLeavesNoneInThePoolWhichBacksOffAndReportsItsAccount(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: "memory_unavailable"}
	k.memory = 402_653_184
	var mu sync.Mutex
	var at []time.Time
	p := startPool(t, k, func(o *PoolOptions) {
		o.handle = func(ho *HandleOptions) {
			owner := ho.Owner
			ho.Owner = func(e HandleEvent) {
				if e.Kind == RunnerRefused {
					mu.Lock()
					at = append(at, time.Now())
					mu.Unlock()
				}
				owner(e)
			}
		}
	})
	p.waitUntil("the refusal", p.refusing)
	want := workerapi.KeeperRefusal("memory_unavailable", nil)
	equal(t, "the status", p.pool.Status(), PoolStatus{Runners: map[string]uint64{"fresh": 0, "idle": 0, "busy": 0, "tainted": 0},
		MemoryBytes: 402_653_184, Refusal: &want})
	// One runner tried again at a time, the wait doubling from a second.
	p.waitUntil("three tries", func() bool { mu.Lock(); defer mu.Unlock(); return len(at) >= 3 })
	mu.Lock()
	first, second := at[1].Sub(at[0]), at[2].Sub(at[1])
	mu.Unlock()
	if first < 900*time.Millisecond || second < 1900*time.Millisecond {
		t.Fatalf("the waits were %v and %v", first, second)
	}
	equal(t, "the counts", p.counts(), "fresh 0 idle 0 busy 0 tainted 0")
	k.set(func(k *poolKeeper) { k.refuseSpawn = nil })
	p.waitCounts("fresh 1 idle 0 busy 0 tainted 0")
	if p.refusing() {
		t.Fatal("the refusal outlived a runner's start")
	}
	p.take("ath_a", "exec_2")
}

func TestARunnerTakenWhileSpawningAndThenRefusedIsGoneForItsOwnerNeverTainted(t *testing.T) {
	k := newPoolKeeper(t)
	gate := make(chan struct{})
	k.refuseSpawn = &spawnRefusal{code: "memory_unavailable", gate: gate}
	p := startPool(t, k)
	h := p.take("ath_a", "exec_1")
	close(gate)
	g := p.gone(h)
	if g.Kind != GoneRefused || !reflect.DeepEqual(*g.Refusal, workerapi.KeeperRefusal("memory_unavailable", nil)) {
		t.Fatalf("the runner ended %+v", g)
	}
	if _, held := p.runner(h); held {
		t.Fatal("the refused runner stayed the pool's")
	}
	equal(t, "the counts", p.counts(), "fresh 0 idle 0 busy 0 tainted 0")
	_, err := p.answer(p.ask("ath_a", "exec_2", soon()))
	refusedWith(t, err, "memory_unavailable")
}

func TestARunnerRefusedOnceMadeKeepsItsPlaceAmongTheRunnersAheadUntilTheKeepersRelease(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	first := p.attachedAfter(func() {
		k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: "exec_failed", made: true} })
	}, "ath_a", "exec_1")
	p.waitUntil("the refusal", p.refusing)
	k.set(func(k *poolKeeper) { k.refuseSpawn = nil })
	// The pool's wait after the refusal runs out: the held runner's place is
	// not the pool's to fill.
	p.waitUntil("the backoff's end", func() bool {
		reply := make(chan int, 1)
		p.pool.box.Put(poolMsg{control: func(s *poolState) { reply <- s.refillAt }})
		return <-reply == 0
	})
	var states []string
	for _, r := range p.pool.Runners() {
		states = append(states, r.State)
	}
	equal(t, "the runners, the spawns, the counts", []any{states, len(k.spawned()), p.counts()},
		[]any{[]string{"busy", "refused"}, 2, "fresh 0 idle 0 busy 1 tainted 1"})

	p.complete(first, "exec_1", true)
	if again := p.take("ath_a", "exec_2"); again != first {
		t.Fatal("ath_a's take got another runner")
	}
	// A start no fresh or idle runner serves asks the keeper, which starts
	// runners again: it is given one, the refusal notwithstanding.
	third := p.take("ath_b", "exec_3")
	p.spawnOf(third)
	k.releaseMade()
	p.waitCounts("fresh 1 idle 0 busy 2 tainted 0")
	p.toldNothingMore(third, 100*time.Millisecond)
	if p.refusing() {
		t.Fatal("the refusal outlived the release")
	}
}

// A start that waits on its own spawn while the keeper refuses runners, and
// is withdrawn while that runner's place still waits for room, gives the
// place up; nothing of the runner was spawned, so no uid was freed, and the
// pool's refusal stands. (Round one of the review, its P1.)
func TestAWithdrawnStartsPlaceGivenUpLeavesTheRefusalStanding(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: protocol.CodeCapacity}
	p := startPool(t, k)
	p.waitUntil("the pool's refusal", p.refusing)
	k.set(func(k *poolKeeper) { k.holdPlaces = true })
	label := p.ask("ath_a", "exec_1", time.Now().Add(20*time.Second))
	var id string
	p.waitUntil("the start waiting on its spawn", func() bool {
		for _, r := range p.pool.Runners() {
			if r.Waited == "exec_1" {
				id = r.ID
				return true
			}
		}
		return false
	})
	p.waitUntil("its place held", func() bool { return slices.Contains(k.heldPlaces(), id) })
	p.pool.Withdraw("exec_1")
	if _, err := p.answer(label); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("the withdrawn start answered %v", err)
	}
	p.waitUntil("its place out of the keeper's queue", func() bool { return !slices.Contains(k.heldPlaces(), id) })
	p.waitUntil("its runner forgotten", func() bool {
		for _, r := range p.pool.Runners() {
			if r.ID == id {
				return false
			}
		}
		return true
	})
	if st := p.pool.Status(); st.Refusal == nil || st.Refusal.Reason != protocol.CodeCapacity {
		t.Fatalf("the pool's refusal after a release that freed no uid: %+v", st.Refusal)
	}
}

// A start withdrawn while it waits on its own spawn, the runner already
// placed, leaves the runner the pool's, spawned ahead: only a place still
// waiting is given up.
func TestAWithdrawnStartsRunnerAlreadyPlacedStaysThePoolsSpawnedAhead(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: protocol.CodeCapacity}
	p := startPool(t, k)
	p.waitUntil("the pool's refusal", p.refusing)
	gate := make(chan struct{})
	k.set(func(k *poolKeeper) { k.refuseSpawn, k.holdSpawns = nil, gate })
	label := p.ask("ath_a", "exec_1", time.Now().Add(20*time.Second))
	var id string
	p.waitUntil("the start waiting on its placed runner", func() bool {
		for _, r := range p.pool.Runners() {
			if r.Waited == "exec_1" && r.Placed {
				id = r.ID
				return true
			}
		}
		return false
	})
	p.pool.Withdraw("exec_1")
	if _, err := p.answer(label); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("the withdrawn start answered %v", err)
	}
	close(gate)
	p.waitUntil("its runner fresh", func() bool {
		for _, r := range p.pool.Runners() {
			if r.ID == id {
				return r.State == "fresh"
			}
		}
		return false
	})
	for _, release := range k.released() {
		if strings.HasPrefix(release, id+" ") {
			t.Fatalf("the placed runner was released: %v", k.released())
		}
	}
}

// The backoff while the keeper refuses runners doubles to its ceiling and
// no further.
func TestTheBackoffStopsDoublingAtItsCeiling(t *testing.T) {
	k := newPoolKeeper(t)
	p := startPool(t, k)
	p.fresh()
	backoff := func(set time.Duration) time.Duration {
		reply := make(chan time.Duration, 1)
		p.pool.box.Put(poolMsg{control: func(s *poolState) {
			if set != 0 {
				s.backoff, s.refillAt = set, 0
				s.refused(workerapi.KeeperRefusal(protocol.CodeCapacity, nil))
			}
			reply <- s.backoff
		}})
		return <-reply
	}
	equal(t, "the backoffs past 16 s and from the ceiling", []time.Duration{backoff(16 * time.Second), backoff(maxBackoff)},
		[]time.Duration{maxBackoff, maxBackoff})
}

// While the keeper refuses runners, a start waiting on its own spawn is
// withdrawn while that runner's place waits for room; another athanor's
// start then waits for that runner's uid, and the keeper's refusal of the
// place for room crosses the withdraw: the handle reads it before the pool's
// release reaches it. The refusal is the waiting take's, so the pool's
// remembered refusal stands. (Round two of the review, its P6.)
func TestARefusalForRoomCrossingAWithdrawWhileATakeWaitsForItsUidLeavesTheRefusal(t *testing.T) {
	k := newPoolKeeper(t)
	k.uids = 1
	k.refuseSpawn = &spawnRefusal{code: protocol.CodeCapacity}
	p := startPool(t, k)
	p.waitUntil("the pool's refusal", p.refusing)
	k.set(func(k *poolKeeper) { k.holdPlaces = true })
	first := p.ask("ath_a", "exec_1", time.Now().Add(20*time.Second))
	var id string
	p.waitUntil("the start waiting on its spawn", func() bool {
		for _, r := range p.pool.Runners() {
			if r.Waited == "exec_1" {
				id = r.ID
				return true
			}
		}
		return false
	})
	p.waitUntil("its place held", func() bool { return slices.Contains(k.heldPlaces(), id) })
	p.waitUntil("its one uid held by it alone", func() bool { return len(p.pool.Runners()) == 1 })
	before := p.pool.Status().Refusal.Reason

	// The pool is held while the withdraw, the second take and the handle's
	// refusal queue behind one another, in that order.
	gate, blocked := make(chan struct{}), make(chan struct{})
	p.pool.box.Put(poolMsg{control: func(*poolState) { close(blocked); <-gate }})
	<-blocked
	p.pool.Withdraw("exec_1")
	second := p.ask("ath_b", "exec_2", time.Now().Add(3*time.Second))
	k.answerPlace(id, &keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: &protocol.Held{Need: 1}})
	queued := func() int {
		p.pool.box.mu.Lock()
		defer p.pool.box.mu.Unlock()
		return len(p.pool.box.queue)
	}
	p.waitUntil("the handle's refusal behind the withdraw and the take", func() bool { return queued() >= 3 })
	close(gate)
	if _, err := p.answer(first); !errors.Is(err, ErrWithdrawn) {
		t.Fatalf("the withdrawn start answered %v", err)
	}
	p.answer(second)
	if st := p.pool.Status(); st.Refusal == nil || st.Refusal.Reason != before {
		t.Fatalf("the pool's refusal after a refusal for room a take waited on: %+v; it was %s", st.Refusal, before)
	}
}

// A handle that fails after its spawn was made, while the keeper refuses
// runners (as its runner attaches, so the pool never hears the attach): the
// release its reader after the failure tells says a spawn was made, so it
// ends the refusal. (Round two of the review, its P8.)
func TestAFailedHandlesReleaseAfterItsSpawnEndsTheRefusal(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: protocol.CodeCapacity}
	var arm, fired atomic.Bool
	var failed atomic.Value
	p := startPool(t, k, func(o *PoolOptions) {
		o.handle = func(ho *HandleOptions) {
			owner, id := ho.Owner, ho.ID
			ho.Owner = func(e HandleEvent) {
				if e.Kind == RunnerReady && arm.Load() && fired.CompareAndSwap(false, true) {
					failed.Store(id)
					panic("the handle's own failure")
				}
				owner(e)
			}
		}
	})
	p.waitUntil("the pool's refusal", p.refusing)
	arm.Store(true)
	k.set(func(k *poolKeeper) { k.refuseSpawn = nil })
	p.waitUntil("a handle failed as its runner attached", func() bool { return fired.Load() })
	id := failed.Load().(string)
	p.waitUntil("its runner forgotten", func() bool {
		for _, r := range p.pool.Runners() {
			if r.ID == id {
				return false
			}
		}
		return true
	})
	if !p.log.has("a runner's release ends the keeper's refusal") {
		t.Fatalf("the release of a spawned runner whose handle failed did not end the refusal; log: %v", p.log.all())
	}
}

// While the keeper refuses runners, the handle of the runner the pool tries
// again dies as its place is answered, before any spawn: its release freed
// no uid, so the refusal stands. (Round two of the review, its R2P8.)
func TestAHandleThatDiesAtItsPlaceDuringARefusalLeavesTheRefusal(t *testing.T) {
	k := newPoolKeeper(t)
	k.refuseSpawn = &spawnRefusal{code: protocol.CodeCapacity}
	var spawned atomic.Int64
	var died atomic.Value
	p := startPool(t, k, func(o *PoolOptions) {
		o.handle = func(ho *HandleOptions) {
			if spawned.Add(1) != 2 {
				return
			}
			id, owner := ho.ID, ho.Owner
			ho.Owner = func(e HandleEvent) {
				if e.Kind == RunnerPlaced {
					died.Store(id)
					panic("the handle dies at its place's answer")
				}
				owner(e)
			}
		}
	})
	p.waitUntil("the keeper's refusal remembered", p.refusing)
	p.waitUntil("the second runner's handle died and was released", func() bool {
		id, _ := died.Load().(string)
		if id == "" {
			return false
		}
		for _, r := range p.pool.Runners() {
			if r.ID == id {
				return false
			}
		}
		return true
	})
	if st := p.pool.Status(); st.Refusal == nil || st.Refusal.Reason != protocol.CodeCapacity {
		t.Fatalf("the refusal after a release that freed no uid: %+v", st.Refusal)
	}
	if p.log.has("a runner's release ends the keeper's refusal") {
		t.Fatal("the release of a runner that never spawned ended the refusal")
	}
}

// A take that finds every uid held, one by the runner the pool spawned ahead
// while the keeper refused runners and that no take waits on, waits on that
// spawn and hears its own answer: the runner once it attaches, or the
// keeper's refusal of it; no other spawn is asked. (The review of C0, its
// finding 1: the take was refused capacity, and the runner then stood fresh.)
func TestATakeFindingEveryUidHeldWaitsOnTheUnclaimedRunnerSpawnedAheadAndHearsItsAnswer(t *testing.T) {
	for _, refused := range []bool{false, true} {
		t.Run(fmt.Sprintf("its spawn refused %t", refused), func(t *testing.T) {
			k := newPoolKeeper(t)
			k.uids = 2
			p := startPool(t, k)
			p.attachedAfter(func() {
				k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: protocol.CodeExecFailed} })
			}, "ath_a", "exec_a")
			p.waitUntil("the refill's refusal", p.refusing)
			k.set(func(k *poolKeeper) { k.refuseSpawn, k.holdPlaces = nil, true })
			p.waitUntil("the refill's retry placing", func() bool { return len(k.heldPlaces()) == 1 })
			retry := k.heldPlaces()[0]
			spawns := len(k.spawned())
			label := p.ask("ath_b", "exec_b", soon())
			// The pool has handled the take once it answers its status.
			_ = p.pool.Status()
			if refused {
				k.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: protocol.CodeExecFailed} })
			}
			k.answerPlace(retry, nil)
			h, err := p.answer(label)
			if refused {
				var keeper *KeeperRefused
				if h != nil || !errors.As(err, &keeper) || keeper.Refusal.Reason != protocol.CodeExecFailed {
					t.Fatalf("the take was answered %v (%v); want the keeper's refusal of the retry", h, err)
				}
			} else if err != nil || h == nil || h.ID() != retry {
				t.Fatalf("the take was answered %v (%v); want the retry %s", h, err, retry)
			}
			equal(t, "the spawns asked since the take", len(k.spawned())-spawns, 1)
		})
	}
}
