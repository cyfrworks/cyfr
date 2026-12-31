// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// ————— the scripted clock —————

// testClock is a clock a test moves: a timer runs, on the goroutine that
// moves the clock past its instant, in the order of their instants, each
// to its end before the next.
type testClock struct {
	mu     sync.Mutex
	now    time.Time
	timers []*testTimer
	seq    int
}

type testTimer struct {
	c       *testClock
	at      time.Time
	seq     int
	f       func()
	stopped bool
}

func newTestClock(ms int64) *testClock { return &testClock{now: time.UnixMilli(ms)} }

func (c *testClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

// AfterFunc sets f to run once the clock passes d from now; one due now
// runs on a goroutine of its own, since its caller may hold the lock f
// takes.
func (c *testClock) AfterFunc(d time.Duration, f func()) Timer {
	c.mu.Lock()
	defer c.mu.Unlock()
	t := &testTimer{c: c, at: c.now.Add(d), f: f}
	if d <= 0 {
		go f()
		t.stopped = true
		return t
	}
	c.seq++
	t.seq = c.seq
	c.timers = append(c.timers, t)
	return t
}

func (t *testTimer) Stop() bool {
	t.c.mu.Lock()
	defer t.c.mu.Unlock()
	was := !t.stopped
	t.stopped = true
	return was
}

// Set moves the clock to at, never back, running every timer due by then.
func (c *testClock) Set(at time.Time) {
	for {
		c.mu.Lock()
		var next *testTimer
		live := c.timers[:0]
		for _, t := range c.timers {
			if !t.stopped {
				live = append(live, t)
			}
		}
		clear(c.timers[len(live):]) // a timer let go holds nothing it would run
		c.timers = live
		for _, t := range c.timers {
			if !t.at.After(at) && (next == nil || t.at.Before(next.at) || t.at.Equal(next.at) && t.seq < next.seq) {
				next = t
			}
		}
		if next == nil {
			if at.After(c.now) {
				c.now = at
			}
			c.mu.Unlock()
			return
		}
		next.stopped = true
		if next.at.After(c.now) {
			c.now = next.at
		}
		c.mu.Unlock()
		next.f()
	}
}

func (c *testClock) Advance(d time.Duration) { c.Set(c.Now().Add(d)) }

// ————— the scripted keeper —————

// scriptKeeper answers the role's asks as a case's given.keeper says, in
// order, each held where it says until the case's keeper_answers step;
// every ask past its script gets the default (placed, spawned, made, a
// measure of 0, the homes it holds). It keeps the account a keeper_saw
// step reads, and models the backends pool's uids a spawn takes.
type scriptKeeper struct {
	t  *testing.T
	mu sync.Mutex

	script    map[string][]json.RawMessage
	homesKept bool
	poolSize  int
	poolFree  int
	quarant   int
	room      *protocol.Held
	stderr    int // bytes each process writes to stderr as it starts

	held   map[string][]*heldAsk
	spawns map[string]*scriptSpawn // by place, the session's id
	order  []*scriptSpawn
	made   map[keptBy]bool

	placed      []protocol.Request // each place asked for that was made
	asked       int                // spawns asked
	placesHeld  map[string]bool
	releases    int
	graces      []int64  // the grace of each release asked, in order
	homeAsks    []string // each home ask: its type, home, athanor and ceiling
	signals     []string
	resizes     [][2]uint64
	packs       int
	diskRemoves int
	attests     []protocol.Request
	rests       []string // each word of a place's rest, in order: its id and what it said
}

// keptBy is a kept home the keeper made, and the athanor whose disk holds it.
type keptBy struct{ athanor, home string }

type heldAsk struct {
	answer chan string
}

// keeperGiven is a case's given.keeper, each list read in order.
type keeperGiven map[string]json.RawMessage

func newScriptKeeper(t *testing.T, given keeperGiven, pool json.RawMessage, room *protocol.Held, stderr int) *scriptKeeper {
	k := &scriptKeeper{t: t, script: map[string][]json.RawMessage{}, homesKept: true, poolSize: 64, poolFree: 64,
		room: room, stderr: stderr, held: map[string][]*heldAsk{}, spawns: map[string]*scriptSpawn{},
		made: map[keptBy]bool{}, placesHeld: map[string]bool{}}
	for name, raw := range given {
		switch name {
		case "homes":
			_ = json.Unmarshal(raw, &k.homesKept)
		case "pool":
			pool = raw
		default:
			var list []json.RawMessage
			if err := json.Unmarshal(raw, &list); err != nil {
				t.Fatalf("given.keeper.%s: %v", name, err)
			}
			k.script[name] = list
		}
	}
	if len(pool) > 0 {
		var unavailable string
		if json.Unmarshal(pool, &unavailable) == nil {
			k.poolSize, k.poolFree = -1, -1
		} else {
			var p struct{ Size, Free, Quarantined int }
			if err := json.Unmarshal(pool, &p); err != nil {
				t.Fatalf("given pool: %v", err)
			}
			k.poolSize, k.poolFree, k.quarant = p.Size, p.Free, p.Quarantined
		}
	}
	return k
}

// next is the next scripted answer of kind, "" past its script; "held"
// waits for its keeper_answers step, or ctx.
func (k *scriptKeeper) next(ctx context.Context, kind string) (json.RawMessage, error) {
	k.mu.Lock()
	list := k.script[kind]
	if len(list) == 0 {
		k.mu.Unlock()
		return nil, nil
	}
	raw := list[0]
	k.script[kind] = list[1:]
	if string(raw) != `"held"` || strings.HasPrefix(kind, "packs_") { // a pack's held is its state
		k.mu.Unlock()
		return raw, nil
	}
	h := &heldAsk{answer: make(chan string, 1)}
	k.held[kind] = append(k.held[kind], h)
	k.mu.Unlock()
	select {
	case a := <-h.answer:
		return json.RawMessage(`"` + a + `"`), nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// answerHeld answers the oldest ask of kind held, once it is held.
func (k *scriptKeeper) answerHeld(kind, answer string) {
	deadline := time.Now().Add(5 * time.Second)
	for {
		k.mu.Lock()
		if hs := k.held[kind]; len(hs) > 0 {
			k.held[kind] = hs[1:]
			k.mu.Unlock()
			hs[0].answer <- answer
			return
		}
		k.mu.Unlock()
		if time.Now().After(deadline) {
			k.t.Fatalf("no %s ask was held for keeper_answers", kind)
		}
		time.Sleep(time.Millisecond) // sleep-ok: polls for the role's held ask, bounded
	}
}

func text(raw json.RawMessage) (string, bool) {
	var s string
	return s, json.Unmarshal(raw, &s) == nil
}

func (k *scriptKeeper) Place(ctx context.Context, req protocol.Request) error {
	raw, err := k.next(ctx, "places")
	if err != nil {
		return err
	}
	k.mu.Lock()
	full := k.room != nil && len(k.placesHeld) >= len(k.room.Mine)
	k.mu.Unlock()
	if raw == nil && full { // the room given is what holds the pool: the places it names
		held := *k.room
		return &keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: &held}
	}
	if raw != nil {
		if code, ok := text(raw); ok && code != "placed" {
			return &keeperclient.Refusal{Code: code}
		}
		if code, ok := text(raw); !ok || code != "placed" {
			var refusal map[string]protocol.Held
			if err := json.Unmarshal(raw, &refusal); err != nil {
				k.t.Errorf("a place's script: %s", raw)
			}
			for code, held := range refusal {
				held := held
				return &keeperclient.Refusal{Code: code, Held: &held}
			}
		}
	}
	k.mu.Lock()
	k.placesHeld[req.ID] = true
	k.placed = append(k.placed, req)
	k.mu.Unlock()
	return nil
}

func (k *scriptKeeper) Rest(id string, rests bool) {
	k.mu.Lock()
	k.rests = append(k.rests, fmt.Sprintf("%s %t", id, rests))
	k.mu.Unlock()
}

func (k *scriptKeeper) Drop(id string) {
	k.mu.Lock()
	delete(k.placesHeld, id)
	k.mu.Unlock()
}

func (k *scriptKeeper) Spawn(req protocol.Request) (Spawn, error) {
	raw, _ := k.next(context.Background(), "spawns")
	k.mu.Lock()
	defer k.mu.Unlock()
	k.asked++
	sp := &scriptSpawn{k: k, req: req, place: req.Place, wake: make(chan struct{}, 1)}
	code := "spawned"
	if raw != nil {
		var isText bool
		if code, isText = text(raw); !isText {
			// A start its person's VM had no room for: refused once made,
			// {"no_memory": held}, and released.
			var refusal map[string]protocol.Held
			if err := json.Unmarshal(raw, &refusal); err != nil || len(refusal) != 1 {
				k.t.Errorf("a spawn's script: %s", raw)
			}
			for refused, held := range refusal {
				sp.spawnID = fmt.Sprintf("sp_%d", k.asked)
				sp.events = append(sp.events, keeperclient.Event{Kind: keeperclient.EventRefused, Code: refused, SpawnID: sp.spawnID, Held: &held},
					keeperclient.Event{Kind: keeperclient.EventReleased, SpawnID: sp.spawnID})
			}
			sp.final = true
			delete(k.placesHeld, req.Place)
			return sp, nil
		}
	}
	switch {
	case code == "spawned" && k.poolSize < 0:
		code = protocol.CodeUnknownPool
	case code == "spawned" && k.poolFree == 0:
		code = protocol.CodeCapacity
	}
	if code != "spawned" {
		delete(k.placesHeld, req.Place) // the keeper frees a place before it refuses
		sp.events = append(sp.events, keeperclient.Event{Kind: keeperclient.EventRefused, Code: code})
		sp.final = true
		return sp, nil
	}
	if k.poolFree > 0 {
		k.poolFree--
		sp.uid = true
	}
	sp.spawnID = fmt.Sprintf("sp_%d", k.asked)
	sp.events = append(sp.events, keeperclient.Event{Kind: keeperclient.EventSpawned, SpawnID: sp.spawnID})
	if k.stderr > 0 {
		sp.events = append(sp.events, keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamStderr,
			Data: []byte(strings.Repeat("e", k.stderr))})
	}
	k.spawns[req.Place] = sp
	k.order = append(k.order, sp)
	return sp, nil
}

func (k *scriptKeeper) Ask(ctx context.Context, req protocol.Request) (any, error) {
	refused := func(code string) error { return &keeperclient.Refusal{Code: code} }
	homeAsk := strings.HasPrefix(req.Type, "home_") || strings.HasPrefix(req.Type, "packs_") || req.Type == protocol.TypeDiskRemove
	if strings.HasPrefix(req.Type, "home_") && req.Type != protocol.TypeHomeList {
		k.mu.Lock()
		ask := strings.TrimSpace(req.Type + " " + req.Home + " " + req.Athanor)
		if req.AthanorMax != nil {
			ask = fmt.Sprintf("%s %d", ask, *req.AthanorMax)
		}
		k.homeAsks = append(k.homeAsks, ask)
		k.mu.Unlock()
	}
	if homeAsk && !k.homesKept {
		return nil, refused(protocol.CodeBadRequest)
	}
	switch req.Type {
	case protocol.TypePool:
		k.mu.Lock()
		defer k.mu.Unlock()
		if k.poolSize < 0 {
			return nil, refused(protocol.CodeUnavailable)
		}
		return protocol.NewPoolReply(req.ID, req.Pool, k.poolSize, k.poolFree, k.quarant), nil
	case protocol.TypeHomeMake:
		k.mu.Lock()
		k.made[keptBy{req.Athanor, req.Home}] = true
		k.mu.Unlock()
		return protocol.NewHomeMade(req.ID, 20001), nil
	case protocol.TypeHomeMeasure:
		raw, err := k.next(ctx, "home_measure")
		if err != nil {
			return nil, err
		}
		if code, ok := text(raw); ok {
			return nil, refused(code)
		}
		var m struct{ Bytes uint64 }
		if raw != nil {
			_ = json.Unmarshal(raw, &m)
		}
		return protocol.NewHomeMeasured(req.ID, m.Bytes), nil
	case protocol.TypeHomeReset, protocol.TypeHomeRetire:
		raw, err := k.next(ctx, "home_reset")
		if err != nil {
			return nil, err
		}
		code, _ := text(raw)
		switch {
		case code == "retired": // no disk holds the home
			return protocol.NewHomeRetired(req.ID), nil
		case code != "" && code != "made":
			return nil, refused(code)
		}
		if req.Type == protocol.TypeHomeRetire {
			k.mu.Lock()
			delete(k.made, keptBy{req.Athanor, req.Home})
			k.mu.Unlock()
			return protocol.NewHomeRetired(req.ID), nil
		}
		return protocol.NewHomeMade(req.ID, 20001), nil
	case protocol.TypeHomeList:
		raw, err := k.next(ctx, "home_list")
		if err != nil {
			return nil, err
		}
		if raw != nil {
			var page struct {
				Homes []protocol.KeptHome `json:"homes"`
				Next  string              `json:"next"`
			}
			_ = json.Unmarshal(raw, &page)
			for i := range page.Homes { // the vectors name an athanor as its home does
				page.Homes[i].Athanor = locushomes.In(req.HomeID, page.Homes[i].Athanor)
			}
			return protocol.NewHomes(req.ID, page.Homes, page.Next), nil
		}
		k.mu.Lock()
		defer k.mu.Unlock()
		homes := make([]protocol.KeptHome, 0, len(k.made))
		for it := range k.made {
			if home, _ := locushomes.Of(it.athanor); home == req.HomeID {
				homes = append(homes, protocol.KeptHome{Home: it.home, Athanor: it.athanor})
			}
		}
		slices.SortFunc(homes, func(a, b protocol.KeptHome) int { return strings.Compare(a.Home, b.Home) })
		return protocol.NewHomes(req.ID, homes, ""), nil
	case protocol.TypeDiskRemove:
		k.mu.Lock()
		k.diskRemoves++
		k.mu.Unlock()
		raw, err := k.next(ctx, "disk_remove")
		if err != nil {
			return nil, err
		}
		state := "removed"
		if raw != nil {
			state, _ = text(raw)
		}
		if state != "removed" && state != "removing" {
			return nil, refused(state)
		}
		return protocol.NewDiskReply(req.ID, state), nil
	case protocol.TypeAttest:
		k.mu.Lock()
		k.attests = append(k.attests, req)
		k.mu.Unlock()
		raw, err := k.next(ctx, "attests")
		if err != nil {
			return nil, err
		}
		if code, _ := text(raw); code != "" {
			return nil, refused(code)
		}
		var vm *protocol.AttestedVM // no person's VM, unless the script says one
		if raw != nil {
			if err := json.Unmarshal(raw, &vm); err != nil {
				k.t.Errorf("an attest's script: %s", raw)
			}
		}
		return protocol.NewAttested(req.ID, vm), nil
	case protocol.TypePacksHold, protocol.TypePacksPut:
		k.mu.Lock()
		k.packs++
		k.mu.Unlock()
		kind := "packs_hold"
		if req.Type == protocol.TypePacksPut {
			kind = "packs_put"
		}
		raw, err := k.next(ctx, kind)
		if err != nil {
			return nil, err
		}
		state := "missing"
		if kind == "packs_put" {
			state = "taken"
			if req.Last != nil && *req.Last {
				state = "held"
			}
		}
		if raw != nil {
			state, _ = text(raw)
		}
		if state == protocol.CodePacksBusy || state == protocol.CodePacksRefused {
			return nil, refused(state)
		}
		return protocol.NewPacksReply(req.ID, state), nil
	}
	return nil, refused(protocol.CodeBadRequest)
}

// saw is the keeper's account by the names a keeper_saw step uses.
func (k *scriptKeeper) saw() map[string]any {
	k.mu.Lock()
	defer k.mu.Unlock()
	signals := append([]string{}, k.signals...)
	resizes := append([][2]uint64{}, k.resizes...)
	graces := append([]int64{}, k.graces...)
	return map[string]any{"spawns": k.asked, "places": len(k.placesHeld), "releases": k.releases, "graces": graces,
		"signals": signals, "resizes": resizes, "packs": k.packs, "disk_removes": k.diskRemoves}
}

// ————— a scripted spawn —————

// scriptSpawn is one spawn the scripted keeper made: the events a case's
// process steps push, read by its session's goroutine.
type scriptSpawn struct {
	k       *scriptKeeper
	place   string
	spawnID string
	uid     bool

	mu      sync.Mutex
	events  []keeperclient.Event
	final   bool // its last event is queued
	waiting bool // its session waits in Next with nothing queued
	done    bool // Next answered ErrSpawnDone
	wake    chan struct{}
	panics  bool // Taken panics, once: a fault inside the session's loop
	write   func([]byte) error

	req    protocol.Request // what it was asked for with
	graces []int64          // under k's lock: the grace of each release of it asked
}

func (s *scriptSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	for {
		s.mu.Lock()
		if len(s.events) > 0 {
			e := s.events[0]
			s.events = s.events[1:]
			s.waiting = false
			s.mu.Unlock()
			return e, nil
		}
		if s.final {
			s.done = true
			s.mu.Unlock()
			return keeperclient.Event{}, keeperclient.ErrSpawnDone
		}
		s.waiting = true
		s.mu.Unlock()
		select {
		case <-s.wake:
		case <-ctx.Done():
			return keeperclient.Event{}, ctx.Err()
		}
	}
}

// push queues events and waits until the session has handled them all:
// it waits in Next again, or was told its last.
func (s *scriptSpawn) push(t *testing.T, events ...keeperclient.Event) {
	s.mu.Lock()
	for _, e := range events {
		if e.Kind == keeperclient.EventReleased {
			s.final = true
		}
		s.events = append(s.events, e)
	}
	s.waiting = false
	s.mu.Unlock()
	select {
	case s.wake <- struct{}{}:
	default:
	}
	deadline := time.Now().Add(5 * time.Second)
	for {
		s.mu.Lock()
		settled := len(s.events) == 0 && (s.waiting || s.done)
		s.mu.Unlock()
		if settled {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("spawn %s's session did not take its events", s.place)
		}
		time.Sleep(200 * time.Microsecond) // sleep-ok: polls for the session's next Next, bounded
	}
}

// heard waits until each session has taken what its process wrote as it
// started, where the case has them write: a session's goroutine reads that
// after its open was answered.
func (k *scriptKeeper) heard(t *testing.T) {
	if k.stderr == 0 {
		return
	}
	k.mu.Lock()
	spawns := slices.Clone(k.order)
	k.mu.Unlock()
	for _, sp := range spawns {
		sp.push(t)
	}
}

func (s *scriptSpawn) Taken() {
	s.mu.Lock()
	p := s.panics
	s.panics = false
	s.mu.Unlock()
	if p {
		panic("a fault inside the session's loop")
	}
}

func (s *scriptSpawn) Write(_ context.Context, _ byte, data []byte) error {
	s.mu.Lock()
	write := s.write
	s.mu.Unlock()
	if write != nil {
		return write(data)
	}
	return nil
}

func (s *scriptSpawn) Signal(sig string) error {
	s.k.mu.Lock()
	s.k.signals = append(s.k.signals, sig)
	s.k.mu.Unlock()
	return nil
}

func (s *scriptSpawn) Resize(rows, cols uint64) error {
	s.k.mu.Lock()
	s.k.resizes = append(s.k.resizes, [2]uint64{rows, cols})
	s.k.mu.Unlock()
	return nil
}

func (s *scriptSpawn) Release(graceMs int64) {
	s.k.mu.Lock()
	s.k.releases++
	s.k.graces = append(s.k.graces, graceMs)
	s.graces = append(s.graces, graceMs)
	s.k.mu.Unlock()
}

// released is the keeper's release of s: its place and its uid are free.
func (s *scriptSpawn) released() {
	s.k.mu.Lock()
	delete(s.k.placesHeld, s.place)
	if s.uid {
		s.uid = false
		s.k.poolFree++
	}
	s.k.mu.Unlock()
}
