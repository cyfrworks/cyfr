// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
)

// The handle's state driven where no runner shapes the case: its events'
// arithmetic at arrivals a runner's own clock spaces, and its failure while
// its place is asked for.

// A runner that keeps exactly to its own budget has its events forwarded as
// the Elixir handle forwards them: the budget counts whole milliseconds of
// its clock (Locus.Runtime.RunnerProcess.taken_from/2), so no gap's
// fraction of one is lost. The runner spends its budget on its own clock
// (control.rs), its guest emitting an event every 0.4 ms for 10 s.
func TestTheEventsBudgetCountsAsTheElixirHandleCounts(t *testing.T) {
	start := time.Unix(1_000_000, 0)
	var at time.Duration
	forwarded := 0
	s := &handleState{o: HandleOptions{ID: "runner_budget", Clock: func() time.Time { return start.Add(at) },
		Events: func(runnerwire.Event) { forwarded++ }, Log: &testLog{}},
		holds: map[string]bool{"exec_1": true}, budget: float64(runnerwire.EventBurst), clockZero: start}
	ev := runnerwire.Event{Name: "engine.authority_entered", Measurements: map[string]uint64{},
		Metadata: map[string]any{"execution_id": "exec_1", "reference": "r"}}
	burst, rate := float64(runnerwire.EventBurst), float64(runnerwire.EventsPerSecond)
	// The runner's budget, on its clock in seconds.
	runnerLeft, runnerAt := burst, time.Duration(0)
	// The Elixir handle's, in whole milliseconds.
	elixirLeft, elixirAt := burst, int64(0)
	sent, elixir := 0, 0
	for at = 0; at < 10*time.Second; at += 400 * time.Microsecond {
		runnerLeft = min(burst, runnerLeft+(at-runnerAt).Seconds()*rate)
		runnerAt = at
		if runnerLeft < 1 {
			continue
		}
		runnerLeft--
		sent++
		s.forwarded(ev)
		now := at.Milliseconds()
		elixirLeft = min(burst, elixirLeft+float64(now-elixirAt)*rate/1000)
		elixirAt = now
		if elixirLeft >= 1 {
			elixirLeft--
			elixir++
		}
	}
	if forwarded != elixir {
		t.Fatalf("of %d events the runner wrote within its budget, the handle forwarded %d and the Elixir handle %d",
			sent, forwarded, elixir)
	}
}

// placedAsCancelled is a keeper that places only once its caller has
// stopped waiting, as one whose `placed` crossed the caller's cancel: the
// place is made, and must be dropped.
type placedAsCancelled struct {
	mu    sync.Mutex
	drops []string
	made  chan struct{}
}

func (k *placedAsCancelled) Place(ctx context.Context, _ protocol.Request) (Placed, error) {
	<-ctx.Done()
	<-k.made
	return Placed{}, nil
}
func (k *placedAsCancelled) Ask(context.Context, protocol.Request) (any, error) { return nil, nil }
func (k *placedAsCancelled) Spawn(protocol.Request) (Spawn, error)              { return nil, nil }
func (k *placedAsCancelled) Drop(id string) {
	k.mu.Lock()
	k.drops = append(k.drops, id)
	k.mu.Unlock()
}

// A handle that fails while its place is asked for gives the place up, and
// drops one the keeper made as the cancel came, before it tells its
// release.
func TestAHandleThatFailsWhileItsPlaceIsAskedForDropsAPlaceMadeAsItGaveUp(t *testing.T) {
	k := &placedAsCancelled{made: make(chan struct{})}
	var told []HandleEventKind
	s := &handleState{h: &Handle{id: "runner_placing"}, o: HandleOptions{ID: "runner_placing", Keeper: k,
		Owner: func(e HandleEvent) { told = append(told, e.Kind) }, Log: &testLog{}}}
	s.ctx, s.cancel = context.WithCancel(context.Background())
	s.place()
	close(k.made)
	s.failed("a panic")
	if len(k.drops) != 1 || k.drops[0] != "runner_placing" || len(told) != 2 || told[1] != RunnerReleased {
		t.Fatalf("drops %v; told %v", k.drops, told)
	}
}
