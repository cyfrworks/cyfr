// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"errors"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// Keeper is what the role asks of the keeper that runs its sessions: a
// session's place, of kind program or terminal for its owner's athanor
// (Place), the word that its program waits or works again (Rest), the drop
// of a place no spawn named (Drop), its spawn in the pool backends, naming
// the place (Spawn), and the role's other asks (Ask): what a home is known by
// (homekeys), the pool, its report of a home for the pool route, a kept home's
// make, measure and retirement, the pages of the list of a home's disks, a
// person's packs and the removal of an athanor's disk. In the image it
// is the keeper itself, through the role's client (Keepers); in the tests a
// scripted keeper, and the keeper's own server for the root tests.
//
// It calls an athanor by its home and what that home knows it as
// (locushomes.In). A home's part of the service, which knows its own athanors
// alone, asks it through ofHome.
//
// The keeper's account of places and spawns is the only one. When the role
// ends, the keeper retires every spawn and place it held and starts it
// again alone, so the role starts with nothing to adopt.
type Keeper interface {
	// Place asks for req's place under req.ID and answers once the keeper
	// placed it, or its refusal (a *keeperclient.Refusal, whose Held says
	// what held the pool for a place refused for room).
	Place(ctx context.Context, req protocol.Request) error
	// Rest says whether the program of the place id waits for its next work.
	Rest(id string, rests bool)
	// Drop frees a place no spawn named.
	Drop(id string)
	// Spawn asks for req's spawn and answers its handle at once.
	Spawn(req protocol.Request) (Spawn, error)
	// Ask sends req and answers the keeper's reply, of the reply's own
	// type, or its refusal.
	Ask(ctx context.Context, req protocol.Request) (any, error)
}

// Spawn is a session's spawn, as keeperclient.Spawn is: its events in
// order (Next), the owner's word for each data event taken (Taken), its
// stdin's writes, a signal to its leader, its terminal's size, and its
// release.
//
// Its events are keeperclient's, and one more: a relay that has not
// attached within attachWait of the keeper's spawned is told as an
// EventRelayFault whose Code is NotAttached. A relay fault and a relay
// not attached are met alike: the service ends the session with no grace,
// and no program is blamed.
type Spawn interface {
	Next(ctx context.Context) (keeperclient.Event, error)
	Taken()
	Write(ctx context.Context, stream byte, data []byte) error
	Signal(sig string) error
	Resize(rows, cols uint64) error
	Release(graceMs int64)
}

// NotAttached is the Code of the relay fault a spawn tells when its relay
// has not attached within attachWait of its spawned.
const NotAttached = "not_attached"

// attachWait is how long a spawn's relay may take to attach once the keeper
// made it: the role's own bound, which nothing on the wire sees. A person's
// VM boots before its spawn is made, so no boot runs inside it.
const attachWait = 10 * time.Second

// Keepers is the keeper behind the role's client c.
func Keepers(c *keeperclient.Client) Keeper { return clientKeeper{c} }

// ofHome is the keeper as the part of one home asks it: every athanor the part
// names is asked for as that home's, a list is asked for of that home alone, and
// a disk listed is named with the athanor as the home knows it. So no home can as
// much as name another's athanor, and none is shown another's disk: a list that
// has one is an answer that does not read.
type ofHome struct {
	Keeper
	home string
}

func (k ofHome) Place(ctx context.Context, req protocol.Request) error {
	req.Athanor = locushomes.In(k.home, req.Athanor)
	return k.Keeper.Place(ctx, req)
}

func (k ofHome) Spawn(req protocol.Request) (Spawn, error) {
	if req.Packs != nil {
		req.Packs = &protocol.SpawnPacks{Athanor: locushomes.In(k.home, req.Packs.Athanor), Digest: req.Packs.Digest}
	}
	return k.Keeper.Spawn(req)
}

func (k ofHome) Ask(ctx context.Context, req protocol.Request) (any, error) {
	if req.Athanor != "" {
		req.Athanor = locushomes.In(k.home, req.Athanor)
	}
	if req.Type == protocol.TypeDiskList {
		req.HomeID = k.home
		if e, is := req.After.Disk(); is {
			req.After = protocol.AfterDisk(protocol.DiskEntry{Athanor: locushomes.In(k.home, e.Athanor), Home: e.Home})
		}
	}
	reply, err := k.Keeper.Ask(ctx, req)
	page, isPage := reply.(protocol.Disks)
	if err != nil || !isPage {
		return reply, err
	}
	its := make([]protocol.Disk, len(page.Disks))
	for i, disk := range page.Disks {
		home, athanor := locushomes.Of(disk.Athanor)
		if home != k.home {
			return nil, errors.New("backends: the keeper listed a disk that is another home's")
		}
		its[i] = protocol.Disk{Athanor: athanor, Homes: disk.Homes}
	}
	page.Disks = its
	return page, nil
}

type clientKeeper struct{ c *keeperclient.Client }

func (k clientKeeper) Place(ctx context.Context, req protocol.Request) error {
	_, err := k.c.Place(ctx, req)
	return err
}

func (k clientKeeper) Rest(id string, rests bool) { k.c.Rest(id, rests) }

func (k clientKeeper) Drop(id string) { k.c.Drop(id) }

func (k clientKeeper) Spawn(req protocol.Request) (Spawn, error) {
	s, err := k.c.Spawn(req)
	if err != nil {
		return nil, err
	}
	return &attachBound{inner: s, wait: attachWait}, nil
}

func (k clientKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	return k.c.Ask(ctx, req)
}

// attachBound is a client's spawn that tells NotAttached once wait has
// passed since its spawned with no relay attached; it is read by one
// goroutine, its session's.
type attachBound struct {
	inner    Spawn
	wait     time.Duration
	by       time.Time // when the relay must have attached; zero once it did or was told
	attached bool
}

func (a *attachBound) Next(ctx context.Context) (keeperclient.Event, error) {
	if a.by.IsZero() {
		e, err := a.inner.Next(ctx)
		a.see(e, err)
		return e, err
	}
	bounded, cancel := context.WithDeadline(ctx, a.by)
	defer cancel()
	e, err := a.inner.Next(bounded)
	if err != nil && ctx.Err() == nil && errors.Is(err, context.DeadlineExceeded) {
		a.by = time.Time{}
		return keeperclient.Event{Kind: keeperclient.EventRelayFault, Code: NotAttached}, nil
	}
	a.see(e, err)
	return e, err
}

// see follows what the relay's attach waits on: armed at spawned, ended at
// attached or once the spawn's end was heard.
func (a *attachBound) see(e keeperclient.Event, err error) {
	if err != nil {
		return
	}
	switch e.Kind {
	case keeperclient.EventSpawned:
		if !a.attached {
			a.by = time.Now().Add(a.wait)
		}
	case keeperclient.EventAttached:
		a.attached, a.by = true, time.Time{}
	case keeperclient.EventExited, keeperclient.EventReleased, keeperclient.EventRefused,
		keeperclient.EventRelayFault, keeperclient.EventChannelLost:
		a.by = time.Time{}
	}
}

func (a *attachBound) Taken() { a.inner.Taken() }
func (a *attachBound) Write(ctx context.Context, stream byte, data []byte) error {
	return a.inner.Write(ctx, stream, data)
}
func (a *attachBound) Signal(sig string) error        { return a.inner.Signal(sig) }
func (a *attachBound) Resize(rows, cols uint64) error { return a.inner.Resize(rows, cols) }
func (a *attachBound) Release(graceMs int64)          { a.inner.Release(graceMs) }

// Logger is the role's log: its lines carry ids, codes and counts, never
// a body, a program's output, an environment value or a key.
type Logger interface {
	Info(format string, args ...any)
	Warn(format string, args ...any)
	Error(format string, args ...any)
}
