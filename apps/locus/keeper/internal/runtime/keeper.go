// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// Keeper is what the runtime service asks of the keeper that runs its
// runners: a runner's place (Place, Drop), its place's kind and athanor and
// the pool's size (Ask: assign, pool), and its spawn (Spawn). In the image it
// is the keeper itself, through the role's client (Keepers). The test build
// alone also has the direct launcher, which runs each runner as a plain
// child of the role (package doc, "The direct launcher"), and the tests a
// scripted keeper for what no real keeper does.
//
// The keeper's account of places and spawns is the only one: the service
// keeps only the places and spawns it asked for, each by its runner's id,
// and releases or drops each itself on every exit path.
type Keeper interface {
	// Place asks for req's place under req.ID and answers it once the
	// keeper placed it, or the keeper's refusal (a *keeperclient.Refusal).
	// A place whose caller stops waiting is dropped.
	Place(ctx context.Context, req protocol.Request) (Placed, error)
	// Ask sends req and answers the keeper's reply, of the reply's own type
	// (an assign's is protocol.Assigned, a pool's protocol.PoolReply), or
	// its refusal.
	Ask(ctx context.Context, req protocol.Request) (any, error)
	// Spawn asks for req's spawn and answers its handle at once.
	Spawn(req protocol.Request) (Spawn, error)
	// Drop frees a place no spawn named.
	Drop(id string)
}

// Placed is a place the keeper made: the memory bound its spawn will run
// under (0 for a keeper that applies none), and the keeper's asks that its
// idle runner give way, while no spawn names it.
type Placed struct {
	MemoryBytes uint64
	GiveWay     <-chan struct{}
}

// Spawn is a spawn's handle, as keeperclient.Spawn is: its events in order
// (Next), the owner's word for each data event taken (Taken), its writes,
// its relay's end, its release and its signals.
type Spawn interface {
	Next(ctx context.Context) (keeperclient.Event, error)
	Taken()
	Write(ctx context.Context, stream byte, data []byte) error
	CloseRelay()
	Release(graceMs int64)
	Signal(sig string) error
	SpawnID() string
}

// Keepers is the keeper behind the role's client c.
func Keepers(c *keeperclient.Client) Keeper { return clientKeeper{c} }

type clientKeeper struct{ c *keeperclient.Client }

func (k clientKeeper) Place(ctx context.Context, req protocol.Request) (Placed, error) {
	p, err := k.c.Place(ctx, req)
	if err != nil {
		return Placed{}, err
	}
	return Placed{MemoryBytes: p.MemoryBytes, GiveWay: p.GiveWay()}, nil
}

func (k clientKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	return k.c.Ask(ctx, req)
}

func (k clientKeeper) Spawn(req protocol.Request) (Spawn, error) {
	s, err := k.c.Spawn(req)
	if err != nil {
		return nil, err
	}
	return s, nil
}

func (k clientKeeper) Drop(id string) { k.c.Drop(id) }
