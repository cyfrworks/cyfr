// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"errors"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// sweepEvery is how often the role measures each capped kept home a
// session runs in and reads the keeper's list of homes: the role's own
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
}

// removal is a disk's removal under way: opens of its athanor are refused
// unavailable until it has answered.
type removal struct{}

func (t *table) homeOfLocked(id, athanor string) *home {
	h := t.homes[id]
	if h == nil {
		h = &home{id: id, athanor: athanor}
		t.homes[id] = h
	}
	return h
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

// endHomeLocked ends every session in the home id, and answers the
// channels closed once each is released.
func (t *table) endHomeLocked(id string, c cause, fx *later) []<-chan struct{} {
	var gone []<-chan struct{}
	for s := range t.live {
		if s.open.HomeID == id {
			t.endLocked(s, c, lb.StopGraceMs, fx)
			gone = append(gone, s.released)
		}
	}
	return gone
}

// ————— the home message —————

func (t *table) homeLocked(m *lb.Home, fx *later) (answer, <-chan answer) {
	h := t.homes[m.HomeID]
	if t.removals[m.Athanor] != nil || t.preparingLocked(m.Athanor, m.HomeID) ||
		h != nil && (h.making != nil || h.change) {
		return refuse("conflict"), nil
	}
	h = t.homeOfLocked(m.HomeID, m.Athanor)
	h.change = true
	h.era++
	gone := t.endHomeLocked(m.HomeID, causeHome, fx)
	return answer{}, t.job(fx, func() answer { return t.changeHome(h, m.Op, gone) })
}

// changeHome resets or retires h once every session in it is released.
func (t *table) changeHome(h *home, op string, gone []<-chan struct{}) answer {
	for _, ch := range gone {
		select {
		case <-ch:
		case <-t.ctx.Done():
			return refuse("unavailable")
		}
	}
	req := protocol.Request{Type: protocol.TypeHomeReset, Home: h.id}
	if op == "retire" {
		req.Type = protocol.TypeHomeRetire
	}
	_, err := t.keeper.Ask(t.ctx, req)
	defer fatal("table.changeHome")
	t.mu.Lock()
	defer t.mu.Unlock()
	h.change = false
	h.era++
	if err != nil {
		return refuse("unavailable")
	}
	if op == "retire" {
		if t.homes[h.id] == h {
			delete(t.homes, h.id)
		}
		return written(lb.WriteHome(lb.HomeAnswer{HomeID: h.id, State: "absent"}))
	}
	h.made, h.measure, h.overCap = true, nil, false
	return written(lb.WriteHome(lb.HomeAnswer{HomeID: h.id, State: "empty"}))
}

// homesList gathers every page of the keeper's list of kept homes.
func (t *table) homesList() answer {
	ids, ok := t.listHomes()
	if !ok {
		return refuse("unavailable")
	}
	return written(lb.WriteHomes(lb.HomesAnswer{Homes: ids}))
}

func (t *table) listHomes() ([]string, bool) {
	ids := []string{}
	var after *protocol.Cursor
	for {
		reply, err := t.keeper.Ask(t.ctx, protocol.Request{Type: protocol.TypeHomeList, After: after})
		page, ok := reply.(protocol.Homes)
		if err != nil || !ok {
			return nil, false
		}
		ids = append(ids, page.IDs...)
		if page.Next == "" {
			return ids, true
		}
		after = protocol.AfterID(page.Next)
	}
}

// ————— a disk's removal —————

func (t *table) removeDiskLocked(m *lb.RemoveDisk, fx *later) (answer, <-chan answer) {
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
	ctx, cancel := context.WithCancel(t.ctx)
	bound := t.clock.AfterFunc(ms(lb.RemoveDiskWaitMs), cancel)
	t.removals[athanor] = &removal{}
	for _, own := range t.owners {
		if own.athanor == athanor {
			t.retireLocked(own, fx)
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
	return answer{}, t.job(fx, func() answer {
		defer cancel()
		defer bound.Stop()
		return t.removeDisk(ctx, athanor, gone)
	})
}

// removeDisk asks the keeper to remove athanor's disk once every session
// of it is released, all within its bound, which ends ctx.
func (t *table) removeDisk(ctx context.Context, athanor string, gone []<-chan struct{}) answer {
	state := ""
	for _, ch := range gone {
		select {
		case <-ch:
		case <-ctx.Done():
			return t.removed(athanor, "")
		}
	}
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
		h := t.homeOfLocked(s.open.HomeID, s.owner.athanor)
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
		era := h.era
		t.mu.Unlock()
		_, err := t.keeper.Ask(t.ctx, protocol.Request{Type: protocol.TypeHomeMake, Home: h.id, Athanor: h.athanor})
		t.mu.Lock()
		close(h.making)
		h.making = nil
		if err != nil {
			code := "unavailable"
			var r *keeperclient.Refusal
			if errors.As(err, &r) && r.Code == protocol.CodeCapacity {
				code = "capacity"
			}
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
	t.mu.Lock()
	h := t.homeOfLocked(s.open.HomeID, s.owner.athanor)
	era := h.era
	t.mu.Unlock()
	bytes, measured := t.measureHome(h.id)
	var fx later
	t.mu.Lock()
	defer func() { t.mu.Unlock(); fx.run() }()
	if measured && h.era == era {
		t.measuredLocked(h, bytes, *s.program.HomeMaxBytes, &fx)
	}
	if h.overCap {
		t.refuseLocked(s, "home_over_cap", nil, &fx)
		return false
	}
	return t.goOnLocked(s, &fx)
}

func (t *table) measureHome(id string) (uint64, bool) {
	reply, err := t.keeper.Ask(t.ctx, protocol.Request{Type: protocol.TypeHomeMeasure, Home: id})
	m, ok := reply.(protocol.HomeMeasured)
	if err != nil || !ok {
		return 0, false
	}
	return m.Bytes, true
}

// measuredLocked is a measure of h: at or past its cap, every session in it
// ends and it is over its cap until a reset or its disk's removal.
func (t *table) measuredLocked(h *home, bytes, cap uint64, fx *later) {
	h.measure = &bytes
	if bytes >= cap && !h.overCap {
		h.overCap = true
		t.endHomeLocked(h.id, causeHome, fx)
	}
}

// ————— the sweep —————

// sweep measures each capped kept home a session runs in, and ends every
// session whose home the keeper's list no longer shows; then it is set
// again.
func (t *table) sweep() {
	defer fatal("table.sweep")
	type capped struct {
		h   *home
		cap uint64
		era uint64
	}
	var measure []capped
	t.mu.Lock()
	kept := false
	for _, own := range t.owners {
		for _, s := range own.sessions {
			if s.open.HomeID == "" || s.stage != stageRunning {
				continue
			}
			kept = true
			if h := t.homes[s.open.HomeID]; h != nil && !h.change && s.program.HomeMaxBytes != nil {
				measure = append(measure, capped{h, *s.program.HomeMaxBytes, h.era})
			}
		}
	}
	t.mu.Unlock()
	if kept && t.ctx.Err() == nil {
		for _, c := range measure {
			if bytes, ok := t.measureHome(c.h.id); ok {
				var fx later
				t.mu.Lock()
				if c.h.era == c.era {
					t.measuredLocked(c.h, bytes, c.cap, &fx)
				}
				t.mu.Unlock()
				fx.run()
			}
		}
		if ids, ok := t.listHomes(); ok {
			listed := make(map[string]bool, len(ids))
			for _, id := range ids {
				listed[id] = true
			}
			var fx later
			t.mu.Lock()
			for _, own := range t.owners {
				for _, s := range own.sessions {
					if s.open.HomeID != "" && s.stage == stageRunning && !listed[s.open.HomeID] {
						t.endLocked(s, causeHome, lb.StopGraceMs, &fx)
					}
				}
			}
			t.mu.Unlock()
			fx.run()
		}
	}
	if t.ctx.Err() == nil {
		t.clock.AfterFunc(sweepEvery, func() { go t.sweep() })
	}
}
