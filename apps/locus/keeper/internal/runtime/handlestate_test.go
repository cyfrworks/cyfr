// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"sync"
	"testing"

	"github.com/cyfr/locus/keeper/internal/protocol"
)

// The handle's state driven where no runner shapes the case: its events'
// arithmetic at arrivals a runner's own clock spaces, and its failure while
// its place is asked for.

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
