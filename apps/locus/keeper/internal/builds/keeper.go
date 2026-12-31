// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"context"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// Keeper is what the builder asks of the keeper that runs its builds: a
// build's place, of kind build for its athanor (Place), the drop of a place
// no spawn named (Drop), its spawn in the pool build, naming the place and
// no bound (Spawn), and the role's other asks (Ask): what a home is known by
// (homekeys), and the role's report of a home, for the pool route. In the image
// it is the keeper itself, through the role's client (Keepers). The test build
// alone also has the direct
// launcher, which runs a build as a plain child of the role (directlaunch.go),
// and the tests a scripted keeper for what no real keeper does.
//
// The keeper's account of places and spawns is the only one: a build keeps
// only the place and the spawn it asked for, and gives each back itself on
// every exit path.
type Keeper interface {
	// Place asks for req's place under req.ID and answers it once the
	// keeper placed it, or the keeper's refusal (a *keeperclient.Refusal).
	// A place whose caller stops waiting is dropped.
	Place(ctx context.Context, req protocol.Request) (Placed, error)
	// Spawn asks for req's spawn and answers its handle at once.
	Spawn(req protocol.Request) (Spawn, error)
	// Drop frees a place no spawn named.
	Drop(id string)
	// Ask sends req and answers the keeper's reply, of the reply's own
	// type (a report's is protocol.Reported), or its refusal.
	Ask(ctx context.Context, req protocol.Request) (any, error)
}

// Placed is a place the keeper made: the memory bound its spawn will run
// under (0 for a keeper that applies none), which a build ended at it is
// refused naming.
type Placed struct {
	MemoryBytes uint64
}

// Spawn is a build's spawn, as keeperclient.Spawn is: its events in order
// (Next), the owner's word for each data event taken (Taken), its standard
// input's writes and its end, its release, and whether the client cut its
// connection under its reader (Cut).
type Spawn interface {
	Next(ctx context.Context) (keeperclient.Event, error)
	Taken()
	Write(ctx context.Context, stream byte, data []byte) error
	EndStdin(ctx context.Context) error
	Release(graceMs int64)
	Cut() bool
}

// Keepers is the keeper behind the role's client c.
func Keepers(c *keeperclient.Client) Keeper { return clientKeeper{c} }

type clientKeeper struct{ c *keeperclient.Client }

func (k clientKeeper) Place(ctx context.Context, req protocol.Request) (Placed, error) {
	p, err := k.c.Place(ctx, req)
	if err != nil {
		return Placed{}, err
	}
	return Placed{MemoryBytes: p.MemoryBytes}, nil
}

func (k clientKeeper) Spawn(req protocol.Request) (Spawn, error) {
	s, err := k.c.Spawn(req)
	if err != nil {
		return nil, err
	}
	return s, nil
}

func (k clientKeeper) Drop(id string) { k.c.Drop(id) }

func (k clientKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	return k.c.Ask(ctx, req)
}

// Logger is the builder's log: its lines carry ids, sizes and reasons,
// never a source, a line of a build's log, a key or a body.
type Logger interface {
	Info(format string, args ...any)
	Warn(format string, args ...any)
	Error(format string, args ...any)
}
