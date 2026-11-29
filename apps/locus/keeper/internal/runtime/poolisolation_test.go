// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"fmt"
	"math/rand/v2"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
)

// Reuse's isolation rule at the pool (D1 (c)): a runner given for one
// athanor's subtree is never given for another's, whatever comes between.
// The runner's own refusal of another athanor's assign, the rule's second
// guard, is held on the real runner (poolrunner_test.go).

// givenOnce says every runner the pool gave a take was given for one
// athanor alone, reading every take's answer the pool told against the
// athanor each label asked for.
func (p *poolRig) givenOnce(athanors map[any]string) {
	p.t.Helper()
	_ = p.pool.Status()
	p.collect()
	given := map[string]string{}
	for _, e := range p.all {
		if e.Kind != PoolTaken || e.Runner == nil {
			continue
		}
		athanor := athanors[e.Label]
		if was, ok := given[e.Runner.ID()]; ok && was != athanor {
			p.t.Fatalf("runner %s was given for %s, then for %s", e.Runner.ID(), was, athanor)
		}
		given[e.Runner.ID()] = athanor
	}
}

func TestAnIdleRunnerOfOneAthanorIsNeverGivenToAnothersTake(t *testing.T) {
	t.Run("another athanor's take gets the fresh runner, then a spawn", func(t *testing.T) {
		p := startPool(t, newPoolKeeper(t))
		a := p.idle("ath_a", "exec_a")
		fresh := p.fresh()
		if b := p.take("ath_b", "exec_b"); b != fresh {
			t.Fatalf("ath_b got %v, not the fresh %v", b, fresh)
		}
		if c := p.take("ath_c", "exec_c"); c == a {
			t.Fatal("ath_c got ath_a's idle runner")
		}
		equal(t, "ath_a's runner", p.state(a), "idle")
	})

	t.Run("with every uid held the idle runner gives way and is never given", func(t *testing.T) {
		k := newPoolKeeper(t)
		k.uids = 2
		p := startPool(t, k)
		a := p.idle("ath_a", "exec_a")
		p.fresh()
		p.take("ath_b", "exec_b")
		c := p.take("ath_c", "exec_c")
		if c == a {
			t.Fatal("ath_c got ath_a's runner")
		}
		p.left(a)
	})

	t.Run("an idle runner asked to give way, or past its idle time, is given to none", func(t *testing.T) {
		var clock atomic.Int64
		p := startPool(t, newPoolKeeper(t), scriptedClock(&clock))
		a := p.idle("ath_a", "exec_a")
		p.giveWay(a)
		label := p.ask("ath_b", "exec_b", soon())
		if b, err := p.answer(label); err != nil || b == a {
			t.Fatalf("ath_b got %v (%v)", b, err)
		}
		p.left(a)

		x := p.idle("ath_x", "exec_x")
		clock.Store(int64(16 * time.Minute / time.Millisecond))
		p.pool.box.Put(poolMsg{timer: &poolTimer{kind: idleDue, runner: x.ID()}})
		if y := p.take("ath_y", "exec_y"); y == x {
			t.Fatal("ath_y got ath_x's runner as its time ran out")
		}
		p.left(x)
	})

	t.Run("its own athanor's takes reuse it while another's never do", func(t *testing.T) {
		p := startPool(t, newPoolKeeper(t))
		a := p.idle("ath_a", "exec_1")
		for i := 2; i <= 4; i++ {
			if again := p.take("ath_a", fmt.Sprintf("exec_%d", i)); again != a {
				t.Fatalf("ath_a's take %d got another runner", i)
			}
			if other := p.take("ath_b", fmt.Sprintf("exec_b%d", i)); other == a {
				t.Fatalf("ath_b's take %d got ath_a's runner", i)
			}
			p.complete(a, fmt.Sprintf("exec_%d", i), true)
			p.waitUntil("ath_a's runner idle", func() bool { return p.state(a) == "idle" })
		}
	})
}

// No order of takes, completions clean and not, kills, exits, give-ways,
// idle expiries and the releases they bring gives a runner to a second
// athanor: each seed plays a different order, and every take's answer is
// read against the athanor it asked for.
func TestNoOrderOfTakesReleasesAndIdleExpiriesGivesARunnerToASecondAthanor(t *testing.T) {
	for seed := uint64(1); seed <= 4; seed++ {
		t.Run(fmt.Sprintf("seed %d", seed), func(t *testing.T) {
			k := newPoolKeeper(t)
			k.uids = 3
			var clock atomic.Int64
			p := startPool(t, k, scriptedClock(&clock), func(o *PoolOptions) { o.IdleTTL = time.Minute })
			rng := rand.New(rand.NewPCG(seed, 0x6e33))
			athanors := map[any]string{}
			busy := map[*Handle]string{}
			pick := func() *Handle {
				for h := range busy {
					return h
				}
				return nil
			}
			pooled := func(state string) *Handle {
				var out []*Handle
				for _, r := range p.pool.Runners() {
					if r.State == state {
						out = append(out, r.Handle)
					}
				}
				if len(out) == 0 {
					return nil
				}
				return out[rng.IntN(len(out))]
			}
			for step := range 40 {
				switch n := rng.IntN(100); {
				case n < 40:
					athanor := []string{"ath_a", "ath_b", "ath_c"}[rng.IntN(3)]
					execution := fmt.Sprintf("exec_%d", step)
					label := p.ask(athanor, execution, time.Now().Add(2*time.Second))
					athanors[label] = athanor
					if h, err := p.answer(label); err == nil {
						busy[h] = execution
					}
				case n < 60:
					if h := pick(); h != nil {
						p.frame(h, runnerwire.Complete{ExecutionID: busy[h], Clean: rng.IntN(5) > 0})
						delete(busy, h)
					}
				case n < 66:
					if h := pick(); h != nil {
						p.pool.Taint(h.ID(), 0, busy[h])
						delete(busy, h)
					}
				case n < 72:
					if h := pick(); h != nil {
						p.frame(h, runnerwire.Exit{Runner: h.ID()})
						delete(busy, h)
					}
				case n < 86:
					clock.Add(rng.Int64N(int64(90 * time.Second / time.Millisecond)))
					if h := pooled("idle"); h != nil {
						p.pool.box.Put(poolMsg{timer: &poolTimer{kind: idleDue, runner: h.ID()}})
					}
				default:
					// The keeper asks only a spawn it made: a runner given up
					// before its spawn (tainted while its place was asked
					// for) is the pool's still, and has none.
					var spawned []*poolSpawn
					runners := p.pool.Runners()
					k.mu.Lock()
					for _, r := range runners {
						if ps := k.spawns[r.ID]; ps != nil {
							spawned = append(spawned, ps)
						}
					}
					k.mu.Unlock()
					if len(spawned) > 0 {
						spawned[rng.IntN(len(spawned))].inject(keeperclient.Event{Kind: keeperclient.EventGiveWay})
					}
				}
			}
			p.givenOnce(athanors)
		})
	}
}
