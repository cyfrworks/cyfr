// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// vectorHome is the home every header of the vectors is of.
const vectorHome = "abcdefghijklmnop"

// testHomes is the keeper's word of the homes, and the clock it is good by, as
// a test says them.
type testHomes struct {
	mu     sync.Mutex
	roots  map[string]string // each home known here, by the hex of its key
	mute   map[string]bool   // the homes nobody can say of
	now    time.Duration
	every  time.Duration
	asked  map[string]int
	before func(home string) // called as a home is asked after, unlocked
}

func newTestHomes() *testHomes {
	return &testHomes{roots: map[string]string{}, mute: map[string]bool{}, asked: map[string]int{}, every: homekeys.Every}
}

// keys are the homes' keys asked of h, a home that has anything here asked
// after every h.every.
func (h *testHomes) keys() *homekeys.Keys {
	k := homekeys.New(h, "")
	k.Clock = func() time.Duration { h.mu.Lock(); defer h.mu.Unlock(); return h.now }
	k.Every, k.Again = h.every, h.every
	return k
}

func (h *testHomes) knows(home, keyHex string) { h.set(func() { h.roots[home] = keyHex }) }
func (h *testHomes) forgets(home string)       { h.set(func() { delete(h.roots, home) }) }
func (h *testHomes) set(change func())         { h.mu.Lock(); defer h.mu.Unlock(); change() }

func (h *testHomes) times(home string) int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.asked[home]
}

func (h *testHomes) Ask(_ context.Context, req protocol.Request) (any, error) {
	h.mu.Lock()
	before := h.before
	h.mu.Unlock()
	if before != nil {
		before(req.HomeID)
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	h.asked[req.HomeID]++
	root, known := h.roots[req.HomeID]
	switch {
	case req.Type != protocol.TypeHomeKey:
		return nil, errors.New("the homes' keeper is asked for something else")
	case h.mute[req.HomeID]:
		return nil, &keeperclient.Refusal{Code: protocol.CodeUnavailable}
	case !known:
		return nil, &keeperclient.Refusal{Code: protocol.CodeUnknownHome}
	}
	return protocol.NewHomeKeyed(req.ID, root), nil
}

// frontKeeper is what the service asks: the keeper within, which a test may put
// another before.
type frontKeeper struct{ Keeper }

// part is home's part of the rig's service, which it has from here on whether
// or not anything was said for the home yet.
func (r *rig) part(t *testing.T, home string) *part {
	t.Helper()
	p, _, code := r.svc.asks(context.Background(), home, func(lb.Keys) bool { return true })
	if code != "" {
		t.Fatalf("%s has no part of the service: %s", home, code)
	}
	return p
}

// table is the vectors' home's.
func (r *rig) table(t *testing.T) *table { t.Helper(); return r.part(t, vectorHome).t }
