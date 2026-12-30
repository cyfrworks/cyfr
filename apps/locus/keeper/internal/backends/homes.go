// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"errors"
	"maps"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// sweepEvery is how often the role measures each capped kept home of a home's
// that a session runs in and reads the keeper's list of them: the role's own
// cadence, which the wire does not fix (Prima's text, "Kept homes").
const sweepEvery = 10 * time.Second

// home is a kept home as the role knows it this boot (Prima's text, "Kept
// homes"): whether it was made, a make or a change of it under way, its
// last measure, whether it is over its cap, and its era, which a reset, a
// retirement or its disk's removal moves on, so a measure answers only
// the home as it was asked.
type home struct {
	id, athanor string
	made        bool
	making      chan struct{}
	change      bool
	measure     *uint64
	overCap     bool
	era         uint64
	sessions    int // how many of the table's are in it
}

// idle is whether nobody is in h and nothing of it is under way, so that it may
// be forgotten: the keeper is asked again once it is named.
func (h *home) idle() bool { return h.sessions == 0 && h.making == nil && !h.change }

// removal is a disk's removal under way: opens of its athanor are refused
// unavailable until it has answered.
type removal struct{}

// A kept home's id belongs, this boot, to the athanor that first named it
// in an open or a home message, until the home is retired, its disk
// removed, the keeper refused it to that athanor (its entry forgotten
// while not made), or it is forgotten idle (maxHomes). Every ask of the keeper of
// a home names its athanor,
// and the keeper refuses one whose home another athanor's disk holds;
// another athanor's message naming a home this boot holds for one is
// refused here, asking the keeper nothing.

// homeOfLocked is the home id, its athanor's from its first naming.
func (t *table) homeOfLocked(id, athanor string) *home {
	h := t.homes[id]
	if h == nil {
		if len(t.homes) >= maxHomes {
			maps.DeleteFunc(t.homes, func(_ string, h *home) bool { return h.idle() })
		}
		h = &home{id: id, athanor: athanor}
		t.homes[id] = h
	}
	return h
}

// homeForLocked is the home id of athanor, nil where another athanor holds
// it this boot.
func (t *table) homeForLocked(id, athanor string) *home {
	if h := t.homeOfLocked(id, athanor); h.athanor == athanor {
		return h
	}
	return nil
}

// forgetUnmadeLocked forgets h where it is still its id's entry and was
// not made: the keeper refused to make it for its athanor.
func (t *table) forgetUnmadeLocked(h *home) {
	if !h.made && t.homes[h.id] == h {
		delete(t.homes, h.id)
	}
}

// preparingLocked is whether an open of athanor (in the home id, where
// named) is being prepared: its place or its home in the making.
func (t *table) preparingLocked(athanor, id string) bool {
	for s := range t.live {
		if s.owner.athanor == athanor && s.stage == stagePreparing && (id == "" || s.open.HomeID == id) {
			return true
		}
	}
	return false
}

// endHomeLocked ends every session of h's athanor in h, and answers the
// channels closed once each is released.
func (t *table) endHomeLocked(h *home, c cause, fx *later) []<-chan struct{} {
	var gone []<-chan struct{}
	for s := range t.live {
		if s.open.HomeID == h.id && s.owner.athanor == h.athanor {
			t.endLocked(s, c, lb.StopGraceMs, fx)
			gone = append(gone, s.released)
		}
	}
	return gone
}

// ————— the home message —————

func (t *table) homeLocked(m *lb.Home, held *listener.Held, fx *later) (answer, <-chan answer) {
	h := t.homes[m.HomeID]
	if h != nil && h.athanor != m.Athanor || t.removals[m.Athanor] != nil || t.preparingLocked(m.Athanor, m.HomeID) ||
		h != nil && (h.making != nil || h.change) {
		return refuse("conflict"), nil
	}
	h = t.homeOfLocked(m.HomeID, m.Athanor)
	h.change = true
	h.era++
	gone := t.endHomeLocked(h, causeHome, fx)
	return answer{}, t.job(fx, held, func(ctx context.Context) answer { return t.changeHome(ctx, h, m, gone) })
}

// changeHome resets or retires h once every session in it is released,
// asking the keeper for h's athanor. The keeper refuses a home another
// athanor's disk holds: then it is answered conflict, its entry forgotten
// where not made. A home no disk holds is made by neither: a retirement
// answers absent, and a reset empty, the home still not made.
func (t *table) changeHome(ctx context.Context, h *home, m *lb.Home, gone []<-chan struct{}) answer {
	req := protocol.Request{Type: protocol.TypeHomeReset, Home: h.id, Athanor: h.athanor, AthanorMax: athanorMax(m.AthanorMemoryBytes)}
	if m.Op == "retire" {
		req.Type = protocol.TypeHomeRetire
	}
	var reply any
	err := allClosed(ctx, gone)
	if err == nil {
		reply, err = t.keeper.Ask(ctx, req)
	}
	defer fatal("table.changeHome")
	t.mu.Lock()
	defer t.mu.Unlock()
	h.change = false
	h.era++
	var r *keeperclient.Refusal
	switch {
	case errors.As(err, &r) && r.Code == protocol.CodeBadRequest:
		t.forgetUnmadeLocked(h)
		return refuse("conflict")
	case err != nil:
		return refuse("unavailable")
	case m.Op == "retire":
		if t.homes[h.id] == h {
			delete(t.homes, h.id)
		}
		return written(lb.WriteHome(lb.HomeAnswer{HomeID: h.id, State: "absent"}))
	}
	_, made := reply.(protocol.HomeMade)
	h.made, h.measure, h.overCap = made, nil, false
	return written(lb.WriteHome(lb.HomeAnswer{HomeID: h.id, State: "empty"}))
}

// homesList gathers every page of the keeper's list of the home's kept homes,
// each named with the athanor whose disk holds it: the keeper's records are the
// authority for that, whatever this boot's table holds.
func (t *table) homesList(ctx context.Context) answer {
	homes, ok := t.listHomes(ctx)
	if !ok {
		return refuse("unavailable")
	}
	return written(lb.WriteHomes(lb.HomesAnswer{Homes: homes}))
}

func (t *table) listHomes(ctx context.Context) ([]lb.KeptHome, bool) {
	homes := []lb.KeptHome{}
	var after *protocol.Cursor
	for {
		reply, err := t.keeper.Ask(ctx, protocol.Request{Type: protocol.TypeHomeList, After: after})
		page, ok := reply.(protocol.Homes)
		if err != nil || !ok {
			return nil, false
		}
		for _, h := range page.Homes {
			homes = append(homes, lb.KeptHome{Athanor: h.Athanor, HomeID: h.Home})
		}
		if page.Next == "" {
			return homes, true
		}
		after = protocol.AfterID(page.Next)
	}
}

// ————— a disk's removal —————

func (t *table) removeDiskLocked(m *lb.RemoveDisk, held *listener.Held, fx *later) (answer, <-chan answer) {
	athanor := m.Athanor
	if t.removals[athanor] != nil || t.preparingLocked(athanor, "") {
		return refuse("conflict"), nil
	}
	for _, h := range t.homes {
		if h.athanor == athanor && (h.change || h.making != nil) {
			return refuse("conflict"), nil
		}
	}
	// Its bound is armed as it is applied, before its request waits.
	ctx, cancel := context.WithCancel(t.word.ctx)
	bound := t.clock.AfterFunc(ms(lb.RemoveDiskWaitMs), cancel)
	t.removals[athanor] = &removal{}
	for _, own := range t.owners {
		if own.athanor == athanor {
			t.retireLocked(own, lb.StopGraceMs, fx)
		}
	}
	var gone []<-chan struct{}
	for s := range t.live {
		if s.owner.athanor == athanor {
			t.endLocked(s, causeRemoval, lb.StopGraceMs, fx)
			gone = append(gone, s.released)
		}
	}
	for _, h := range t.homes {
		if h.athanor == athanor {
			h.era++
		}
	}
	return answer{}, t.job(fx, held, func(context.Context) answer {
		defer cancel()
		defer bound.Stop()
		return t.removeDisk(ctx, athanor, gone)
	})
}

// removeDisk asks the keeper to remove athanor's disk once every session
// of it is released, all within its bound, which ends ctx.
func (t *table) removeDisk(ctx context.Context, athanor string, gone []<-chan struct{}) answer {
	if allClosed(ctx, gone) != nil {
		return t.removed(athanor, "")
	}
	state := ""
	reply, err := t.keeper.Ask(ctx, protocol.Request{Type: protocol.TypeDiskRemove, Athanor: athanor})
	if d, ok := reply.(protocol.DiskReply); err == nil && ok && (d.State == "removed" || d.State == "removing") {
		state = d.State
	}
	return t.removed(athanor, state)
}

// removed answers a removal: removed or removing, its homes forgotten, or
// unavailable, which says nothing of the disk.
func (t *table) removed(athanor, state string) answer {
	defer fatal("table.removed")
	t.mu.Lock()
	defer t.mu.Unlock()
	delete(t.removals, athanor)
	if state == "" {
		return refuse("unavailable")
	}
	for id, h := range t.homes {
		if h.athanor == athanor {
			delete(t.homes, id)
		}
	}
	return written(lb.WriteRemoveDisk(lb.RemoveDiskAnswer{Athanor: athanor, State: state}))
}

// ————— a session's kept home —————

// homeReady makes s's kept home where this boot has not, once: an open of
// a home whose make is under way waits for it. false where s's open was
// refused meanwhile.
func (t *table) homeReady(s *session) bool {
	defer fatal("table.homeReady")
	for {
		var fx later
		t.mu.Lock()
		if !t.goOnLocked(s, &fx) {
			t.mu.Unlock()
			fx.run()
			return false
		}
		h := t.homeForLocked(s.open.HomeID, s.owner.athanor)
		if h == nil {
			t.refuseLocked(s, homeElsewhere, nil, &fx)
			t.mu.Unlock()
			fx.run()
			return false
		}
		if h.made {
			t.mu.Unlock()
			return true
		}
		if wait := h.making; wait != nil {
			t.mu.Unlock()
			select {
			case <-wait:
			case <-s.stopped:
			case <-t.ctx.Done():
				return false
			}
			continue
		}
		h.making = make(chan struct{})
		era, ctx := h.era, t.word.ctx
		t.mu.Unlock()
		_, err := t.keeper.Ask(ctx, protocol.Request{Type: protocol.TypeHomeMake, Home: h.id, Athanor: h.athanor})
		t.mu.Lock()
		close(h.making)
		h.making = nil
		if err != nil {
			code := "unavailable"
			var r *keeperclient.Refusal
			switch {
			case errors.As(err, &r) && r.Code == protocol.CodeCapacity:
				code = "capacity"
			case errors.As(err, &r) && r.Code == protocol.CodeBadRequest:
				code = homeElsewhere // another athanor's disk holds it
			}
			t.forgetUnmadeLocked(h)
			t.refuseLocked(s, code, nil, &fx)
			t.mu.Unlock()
			fx.run()
			return false
		}
		if h.era == era {
			h.made = true
		}
		t.mu.Unlock()
	}
}

// measureBeforeSpawn measures s's capped home before its process starts:
// a home at or past its cap has its sessions ended and refuses s
// home_over_cap; a measure not taken leaves the last standing.
func (t *table) measureBeforeSpawn(s *session) bool {
	defer fatal("table.measureBeforeSpawn")
	var fx later
	t.mu.Lock()
	h := t.homeForLocked(s.open.HomeID, s.owner.athanor)
	if h == nil {
		t.refuseLocked(s, homeElsewhere, nil, &fx)
		t.mu.Unlock()
		fx.run()
		return false
	}
	era, ctx := h.era, t.word.ctx
	t.mu.Unlock()
	bytes, measured := t.measureHome(ctx, h.id, h.athanor)
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	if measured && h.era == era && t.homes[h.id] == h {
		t.measuredLocked(h, bytes, *s.program.HomeMaxBytes, &fx)
	}
	if h.overCap {
		t.refuseLocked(s, "home_over_cap", nil, &fx)
		return false
	}
	return t.goOnLocked(s, &fx)
}

func (t *table) measureHome(ctx context.Context, id, athanor string) (uint64, bool) {
	reply, err := t.keeper.Ask(ctx, protocol.Request{Type: protocol.TypeHomeMeasure, Home: id, Athanor: athanor})
	m, ok := reply.(protocol.HomeMeasured)
	if err != nil || !ok {
		return 0, false
	}
	return m.Bytes, true
}

// isFull is whether h was found at or past its cap and holds that much for p
// too, whose cap may be another by now. It is measured anew before a session
// of a program that gives it more room starts in it.
func (h *home) isFull(p lb.Program) bool {
	return h.overCap && p.HomeMaxBytes != nil && (h.measure == nil || *h.measure >= *p.HomeMaxBytes)
}

// measuredLocked is a measure of h: at or past its cap, every session in it
// ends and it is over its cap until a reset, its disk's removal, or more room.
func (t *table) measuredLocked(h *home, bytes, cap uint64, fx *later) {
	h.measure = &bytes
	was := h.overCap
	h.overCap = bytes >= cap
	if h.overCap && !was {
		t.endHomeLocked(h, causeHome, fx)
	}
}

// ————— the sweep —————

// sweep measures each capped kept home a session runs in, and ends every
// session whose home the keeper's list no longer shows: only a session
// that ran in its home, of the same era, when the list was asked for, so
// a home made since is never judged by a list taken before it.
func (t *table) sweep() {
	defer fatal("table.sweep")
	type inHome struct {
		s       *session
		h       *home
		era     uint64
		measure bool // a capped home no change runs on
	}
	var running []inHome
	t.mu.Lock()
	ctx := t.word.ctx
	for _, own := range t.owners {
		for _, s := range own.sessions {
			if h := t.homes[s.open.HomeID]; s.open.HomeID != "" && s.stage == stageRunning && h != nil && h.athanor == own.athanor {
				running = append(running, inHome{s, h, h.era, !h.change && s.program.HomeMaxBytes != nil})
			}
		}
	}
	t.mu.Unlock()
	if len(running) == 0 || ctx.Err() != nil {
		return
	}
	for _, r := range running {
		// Asked only of a home still its athanor's at the era it was
		// listed: one retired or changed since is no more its to ask.
		t.mu.Lock()
		still := r.measure && t.homes[r.h.id] == r.h && r.h.era == r.era && !r.h.change
		t.mu.Unlock()
		if !still {
			continue
		}
		if bytes, ok := t.measureHome(ctx, r.h.id, r.h.athanor); ok {
			var fx later
			t.mu.Lock()
			if r.h.era == r.era && t.homes[r.h.id] == r.h {
				t.measuredLocked(r.h, bytes, *r.s.program.HomeMaxBytes, &fx)
			}
			t.mu.Unlock()
			fx.run()
		}
	}
	if homes, ok := t.listHomes(ctx); ok {
		listed := make(map[string]bool, len(homes))
		for _, h := range homes {
			listed[h.HomeID] = true
		}
		var fx later
		t.mu.Lock()
		for _, r := range running {
			if r.s.stage == stageRunning && r.h.era == r.era && t.homes[r.h.id] == r.h && !listed[r.h.id] {
				t.endLocked(r.s, causeHome, lb.StopGraceMs, &fx)
			}
		}
		t.mu.Unlock()
		fx.run()
	}
}
