// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"fmt"
	"math/rand/v2"
	goruntime "runtime"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
)

// Seeded orders of everything the keeper, the runners and the pool's owner
// can do, over a keeper of places and spawns held in memory (memKeeper), so
// that many seeds of many steps stay cheap: the generator found a take
// overwriting another's wait (round one of the review, its M4) on every seed.

// memKeeper is a keeper of places and spawns held in memory, its decisions
// set by the generator.
type memKeeper struct {
	mu   sync.Mutex
	uids int

	holdPlaces bool
	held       map[string]chan error // places waiting for the generator's answer
	places     map[string]bool       // places made, not yet freed
	spawns     map[string]*memSpawn  // spawns live at the keeper, each holding a uid
	holdRel    map[string]bool       // spawns whose release the keeper sits on
	pendingRel map[string]bool
	refuseCode string // refuse every spawn with it
	refuseMade bool   // once made, its release following
	refusals   int
	pastUids   int               // spawns asked with every uid held, whatever it answered
	runAth     map[string]string // each place's athanor, as its first run assign named it
	runs       int               // run assigns
	cross      []string
}

func newMemKeeper(uids int) *memKeeper {
	return &memKeeper{uids: uids, held: map[string]chan error{}, places: map[string]bool{},
		spawns: map[string]*memSpawn{}, holdRel: map[string]bool{}, pendingRel: map[string]bool{}, runAth: map[string]string{}}
}

func (k *memKeeper) Place(ctx context.Context, req protocol.Request) (Placed, error) {
	k.mu.Lock()
	if !k.holdPlaces {
		k.places[req.ID] = true
		k.mu.Unlock()
		return Placed{}, nil
	}
	c := make(chan error, 1)
	k.held[req.ID] = c
	k.mu.Unlock()
	select {
	case err := <-c:
		if err != nil {
			return Placed{}, err
		}
		k.mu.Lock()
		k.places[req.ID] = true
		k.mu.Unlock()
		return Placed{}, nil
	case <-ctx.Done():
		k.mu.Lock()
		delete(k.held, req.ID)
		k.mu.Unlock()
		return Placed{}, ctx.Err()
	}
}

func (k *memKeeper) answerHeld(id string, err error) {
	k.mu.Lock()
	c := k.held[id]
	delete(k.held, id)
	k.mu.Unlock()
	if c != nil {
		c <- err
	}
}

func (k *memKeeper) heldIDs() []string {
	k.mu.Lock()
	defer k.mu.Unlock()
	var out []string
	for id := range k.held {
		out = append(out, id)
	}
	slices.Sort(out)
	return out
}

func (k *memKeeper) Ask(_ context.Context, req protocol.Request) (any, error) {
	switch req.Type {
	case protocol.TypePool:
		return protocol.NewPoolReply(req.ID, req.Pool, k.uids, k.uids, 0), nil
	case protocol.TypeAssign:
		k.mu.Lock()
		defer k.mu.Unlock()
		if req.Kind == protocol.KindRun {
			k.runs++
			if was, ok := k.runAth[req.Place]; ok && was != req.Athanor {
				k.cross = append(k.cross, req.Place+": "+was+" then "+req.Athanor)
			} else {
				k.runAth[req.Place] = req.Athanor
			}
		}
		return protocol.NewAssigned(req.ID), nil
	}
	return nil, &keeperclient.Refusal{Code: protocol.CodeUnavailable}
}

func (k *memKeeper) Spawn(req protocol.Request) (Spawn, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	s := &memSpawn{k: k, id: req.Place, signal: make(chan struct{}, 1)}
	// Counted against what holds a uid as it is asked, whatever the keeper
	// answers it.
	if len(k.spawns) >= k.uids {
		k.pastUids++
	}
	switch {
	case k.refuseCode != "" && k.refuseMade:
		k.refusals++
		k.spawns[req.Place] = s
		s.q = []keeperclient.Event{{Kind: keeperclient.EventRefused, Code: k.refuseCode, SpawnID: "made-" + req.Place}}
		k.freeLocked(s)
	case k.refuseCode != "" || len(k.spawns) >= k.uids:
		k.refusals++
		delete(k.places, req.Place)
		// With no uid free the keeper answers capacity (uid_busy is a
		// disk's uid's, which this keeper has none of).
		code := k.refuseCode
		if code == "" {
			code = protocol.CodeCapacity
		}
		s.q = []keeperclient.Event{{Kind: keeperclient.EventRefused, Code: code}}
		s.last = true
	default:
		k.spawns[req.Place] = s
		s.q = []keeperclient.Event{{Kind: keeperclient.EventSpawned, SpawnID: "s-" + req.Place, PID: 1}, {Kind: keeperclient.EventAttached}}
	}
	return s, nil
}

func (k *memKeeper) Drop(id string) {
	k.mu.Lock()
	defer k.mu.Unlock()
	delete(k.places, id)
}

// freeLocked frees s at the keeper and tells its owner what is left of it,
// its release last.
func (k *memKeeper) freeLocked(s *memSpawn) {
	if s.freed {
		return
	}
	s.freed = true
	delete(k.spawns, s.id)
	delete(k.places, s.id)
	delete(k.pendingRel, s.id)
	s.mu.Lock()
	if !s.closedSent {
		s.closedSent = true
		s.q = append(s.q, keeperclient.Event{Kind: keeperclient.EventControlClosed})
	}
	if !s.exitedSent {
		s.exitedSent = true
		s.q = append(s.q, keeperclient.Event{Kind: keeperclient.EventExited, Exit: protocol.Exited{Type: "exited"}})
	}
	s.q = append(s.q, keeperclient.Event{Kind: keeperclient.EventReleased})
	s.last = true
	s.mu.Unlock()
	s.poke()
}

// liveLocked is every id the keeper holds a place or a spawn of.
func (k *memKeeper) liveLocked() []string {
	var out []string
	for id := range k.places {
		out = append(out, id)
	}
	for id := range k.spawns {
		if !k.places[id] {
			out = append(out, id)
		}
	}
	return out
}

func (k *memKeeper) unhold(id string) {
	k.mu.Lock()
	defer k.mu.Unlock()
	delete(k.holdRel, id)
	if k.pendingRel[id] {
		if s := k.spawns[id]; s != nil {
			k.freeLocked(s)
		}
	}
}

func (k *memKeeper) live(id string) *memSpawn {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.spawns[id]
}

// memSpawn is a spawn of memKeeper's: its events those the keeper and the
// generator push, each data event counted against the owner's words.
type memSpawn struct {
	k      *memKeeper
	id     string
	signal chan struct{}

	mu         sync.Mutex
	q          []keeperclient.Event
	last       bool // q ends with its last event
	done       bool
	closedSent bool
	exitedSent bool
	freed      bool // guarded by k.mu
	dataOut    atomic.Int64
	words      atomic.Int64
}

func (s *memSpawn) poke() {
	select {
	case s.signal <- struct{}{}:
	default:
	}
}

func (s *memSpawn) push(e keeperclient.Event) {
	s.mu.Lock()
	if s.last {
		s.mu.Unlock()
		return
	}
	switch e.Kind {
	case keeperclient.EventControlClosed:
		if s.closedSent {
			s.mu.Unlock()
			return
		}
		s.closedSent = true
	case keeperclient.EventExited:
		if s.exitedSent {
			s.mu.Unlock()
			return
		}
		s.exitedSent = true
	}
	s.q = append(s.q, e)
	s.mu.Unlock()
	s.poke()
}

func (s *memSpawn) Next(ctx context.Context) (keeperclient.Event, error) {
	for {
		s.mu.Lock()
		if len(s.q) > 0 {
			e := s.q[0]
			s.q = s.q[1:]
			if e.Kind == keeperclient.EventData {
				s.dataOut.Add(1)
			}
			if len(s.q) == 0 && s.last {
				s.done = true
			}
			s.mu.Unlock()
			return e, nil
		}
		if s.done || s.last {
			s.mu.Unlock()
			return keeperclient.Event{}, keeperclient.ErrSpawnDone
		}
		s.mu.Unlock()
		select {
		case <-s.signal:
		case <-ctx.Done():
			return keeperclient.Event{}, ctx.Err()
		}
	}
}

func (s *memSpawn) Taken() { s.words.Add(1) }

func (s *memSpawn) Write(context.Context, byte, []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.last || s.closedSent {
		return keeperclient.ErrControlClosed
	}
	return nil
}

func (s *memSpawn) CloseRelay() {}

func (s *memSpawn) Release(int64) {
	s.k.mu.Lock()
	defer s.k.mu.Unlock()
	if s.freed {
		return
	}
	if s.k.holdRel[s.id] {
		s.k.pendingRel[s.id] = true
		return
	}
	s.k.freeLocked(s)
}

// ordersIn is one thing put to the pool, in the pool's own order: a take, a
// taint, a handle's event.
type ordersIn struct {
	seq    int
	runner string
	kind   HandleEventKind
	msg    runnerwire.Message
	take   *Take
}

type ordersTold struct {
	e  PoolEvent
	at time.Time
}

func ordersLine(m runnerwire.Message) []byte {
	line, err := runnerwire.Encode(m)
	if err != nil {
		panic(err)
	}
	return line
}

// No order of takes, assigns, completions clean and not, kills, exit frames,
// closes, deaths, give-ways, idle expiries, places held, answered and
// refused, spawns refused, releases held and given, withdrawals, cancels and
// children breaks the pool's rules: no runner is given for two athanors, and
// no place runs for two; no spawn is asked past the keeper's uids; a runner
// is given again only after its last subtree ended cleanly and before any
// end of it was heard; every take is answered once, by its deadline and a
// second; every place or spawn the keeper holds is still the pool's; each
// subtree's end is told once. Twenty seeds of 1,000 steps each, at four
// processors and at one.
func TestNoOrderOfEventsBreaksThePoolsRules(t *testing.T) {
	for _, procs := range []int{4, 1} {
		t.Run(fmt.Sprintf("%d processors", procs), func(t *testing.T) {
			defer goruntime.GOMAXPROCS(goruntime.GOMAXPROCS(procs))
			for seed := uint64(1); seed <= 20; seed++ {
				t.Run(fmt.Sprintf("seed %d", seed), func(t *testing.T) { ordersRun(t, seed, 1000) })
			}
		})
	}
}

func ordersRun(t *testing.T, seed uint64, steps int) {
	rng := rand.New(rand.NewPCG(seed, 0x0a8))
	k := newMemKeeper(2 + rng.IntN(4))
	host := runtimetest.Start(t)
	var recMu sync.Mutex
	var seq int
	var ins []ordersIn
	var told []ordersTold
	var gate sync.Mutex // the order of everything the generator puts to the pool
	var clock atomic.Int64
	start := time.Now()
	o := PoolOptions{
		ServiceID: testService, Boot: testBoot, Keeper: k, Command: []string{"x"},
		Owner: func(e PoolEvent) {
			recMu.Lock()
			told = append(told, ordersTold{e: e, at: time.Now()})
			recMu.Unlock()
		},
		Relay:         RelayOptions{Host: NewHostClient(), Count: count.New(1 << 20)},
		WatchdogGrace: time.Second, IdleTTL: time.Hour, Log: &testLog{},
		retireBound: 150 * time.Millisecond,
		clock:       func() time.Time { return start.Add(time.Duration(clock.Load()) * time.Millisecond) },
	}
	o.handle = func(h *HandleOptions) {
		put, id := h.Owner, h.ID
		h.Owner = func(e HandleEvent) {
			gate.Lock()
			recMu.Lock()
			seq++
			ins = append(ins, ordersIn{seq: seq, runner: id, kind: e.Kind, msg: e.Message})
			recMu.Unlock()
			put(e)
			gate.Unlock()
		}
	}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	pool, err := StartPool(ctx, o)
	if err != nil {
		t.Fatal(err)
	}
	put := func(in ordersIn, f func()) {
		gate.Lock()
		recMu.Lock()
		seq++
		in.seq = seq
		ins = append(ins, in)
		recMu.Unlock()
		f()
		gate.Unlock()
	}

	athanorOf := map[any]string{}
	deadlines := map[any]time.Time{}
	execs := map[any]string{}
	works := map[any]Work{}
	assigned := map[any]bool{}
	var assigns sync.WaitGroup
	busy := map[string]*Handle{}
	labels := 0
	athanors := []string{"ath_a", "ath_b", "ath_A", "ath_a/", "ath_c", "a"}

	// readTold reads the owner's view: a runner is busy from its take's
	// answer to the first end told, and each take answered with a runner is
	// assigned its work, of the take's athanor, as the service does.
	readTold := func() {
		recMu.Lock()
		all := append([]ordersTold(nil), told...)
		recMu.Unlock()
		ended := map[string]bool{}
		latest := map[string]PoolEvent{}
		for _, tl := range all {
			e := tl.e
			if e.Runner == nil {
				continue
			}
			switch e.Kind {
			case PoolTaken:
				ended[e.Runner.ID()] = false
				latest[e.Runner.ID()] = e
				if !assigned[e.Label] {
					assigned[e.Label] = true
					h, w := e.Runner, works[e.Label]
					assigns.Add(1)
					go func() { defer assigns.Done(); _ = h.Assign(w) }()
				}
			case PoolComplete, PoolExit, PoolGone:
				ended[e.Runner.ID()] = true
			}
		}
		clear(busy)
		for id, e := range latest {
			if !ended[id] {
				busy[id] = e.Runner
			}
		}
	}
	anyBusy := func() (string, *Handle) {
		ids := make([]string, 0, len(busy))
		for id := range busy {
			ids = append(ids, id)
		}
		if len(ids) == 0 {
			return "", nil
		}
		slices.Sort(ids)
		id := ids[rng.IntN(len(ids))]
		return id, busy[id]
	}
	anyLive := func() *memSpawn {
		k.mu.Lock()
		defer k.mu.Unlock()
		ids := make([]string, 0, len(k.spawns))
		for id := range k.spawns {
			ids = append(ids, id)
		}
		if len(ids) == 0 {
			return nil
		}
		slices.Sort(ids)
		return k.spawns[ids[rng.IntN(len(ids))]]
	}
	execFor := func(h *Handle) string {
		recMu.Lock()
		defer recMu.Unlock()
		for i := len(told) - 1; i >= 0; i-- {
			if e := told[i].e; e.Kind == PoolTaken && e.Runner == h {
				return execs[e.Label]
			}
		}
		return ""
	}
	checkKeeper := func(where int) {
		k.mu.Lock()
		live := k.liveLocked()
		runners := pool.Runners()
		k.mu.Unlock()
		held := map[string]bool{}
		for _, r := range runners {
			held[r.ID] = true
		}
		for _, id := range live {
			if !held[id] {
				t.Fatalf("step %d: the keeper holds %s, which the pool forgot", where, id)
			}
		}
	}

	for step := 0; step < steps; step++ {
		readTold()
		switch n := rng.IntN(100); {
		case n < 28: // a take
			labels++
			label := labels
			ath := athanors[rng.IntN(len(athanors))]
			a := host.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, AthanorID: ath})
			d := time.Now().Add(time.Duration(20+rng.IntN(400)) * time.Millisecond)
			athanorOf[label], deadlines[label], execs[label] = ath, d, a.Assignment.ExecutionID
			works[label] = Work{Assignment: a.Assignment, Input: a.Input, Keys: a.Keys, HostURL: host.URL, Deadline: d}
			tk := Take{Athanor: ath, ExecutionID: a.Assignment.ExecutionID, Deadline: d, Label: label}
			put(ordersIn{take: &tk}, func() { pool.Take(tk) })
		case n < 42: // a busy runner completes
			if id, h := anyBusy(); h != nil {
				if s := k.live(id); s != nil {
					s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl,
						Data: ordersLine(runnerwire.Complete{ExecutionID: execFor(h), Clean: rng.IntN(4) > 0})})
				}
			}
		case n < 47: // a kill
			if id, h := anyBusy(); h != nil {
				exec := execFor(h)
				if rng.IntN(5) == 0 {
					exec = "exec_other"
				}
				put(ordersIn{runner: id}, func() { pool.Taint(id, int64(rng.IntN(50)), exec) })
			}
		case n < 51: // an exit frame
			if s := anyLive(); s != nil {
				s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl, Data: ordersLine(runnerwire.Exit{Runner: s.id})})
			}
		case n < 54: // the control channel ends
			if s := anyLive(); s != nil {
				s.push(keeperclient.Event{Kind: keeperclient.EventControlClosed})
			}
		case n < 57: // the process dies
			if s := anyLive(); s != nil {
				if rng.IntN(2) == 0 {
					s.push(keeperclient.Event{Kind: keeperclient.EventControlClosed})
				}
				s.push(keeperclient.Event{Kind: keeperclient.EventExited, Exit: protocol.Exited{Type: "exited"}})
			}
		case n < 63: // a give way
			if s := anyLive(); s != nil {
				s.push(keeperclient.Event{Kind: keeperclient.EventGiveWay})
			}
		case n < 69: // an idle runner's time
			clock.Add(int64(rng.IntN(90)) * 60_000)
			for _, r := range pool.Runners() {
				if r.State == "idle" && rng.IntN(2) == 0 {
					id := r.ID
					put(ordersIn{runner: id}, func() { pool.box.Put(poolMsg{timer: &poolTimer{kind: idleDue, runner: id}}) })
				}
			}
		case n < 76: // places held, or answered
			if rng.IntN(3) == 0 {
				k.mu.Lock()
				k.holdPlaces = !k.holdPlaces
				k.mu.Unlock()
			}
			for _, id := range k.heldIDs() {
				switch rng.IntN(4) {
				case 0:
					k.answerHeld(id, nil)
				case 1:
					k.answerHeld(id, &keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: &protocol.Held{Need: 1}})
				case 2:
					k.answerHeld(id, &keeperclient.Refusal{Code: protocol.CodeCapacity})
				}
			}
		case n < 80: // the keeper refuses spawns, or stops
			k.mu.Lock()
			switch rng.IntN(4) {
			case 0:
				k.refuseCode, k.refuseMade = protocol.CodeCapacity, false
			case 1:
				k.refuseCode, k.refuseMade = protocol.CodeMemoryUnavailable, true
			default:
				k.refuseCode = ""
			}
			k.mu.Unlock()
		case n < 86: // the keeper sits on a release, or gives it
			if s := anyLive(); s != nil {
				k.mu.Lock()
				on := !k.holdRel[s.id]
				if on {
					k.holdRel[s.id] = true
				}
				k.mu.Unlock()
				if !on {
					k.unhold(s.id)
				}
			}
		case n < 90: // a withdraw
			if labels > 0 {
				exec := execs[1+rng.IntN(labels)]
				put(ordersIn{}, func() { pool.Withdraw(exec) })
			}
		case n < 93: // a cancel_child
			if id, h := anyBusy(); h != nil {
				put(ordersIn{}, func() { pool.CancelChildOf(id, "exec_child") })
			}
		default: // a child of a busy runner
			if id, h := anyBusy(); h != nil {
				if s := k.live(id); s != nil {
					s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl,
						Data: ordersLine(runnerwire.Child{ExecutionID: "c_" + strconv.Itoa(step), Attempt: "att_" + strconv.Itoa(step)})})
				}
			}
		}
		if rng.IntN(3) == 0 {
			time.Sleep(time.Duration(rng.IntN(3)) * time.Millisecond) // sleep-ok: lets the handles run between the generator's steps, a span the seed draws
		}
		if step%25 == 0 {
			checkKeeper(step)
		}
	}

	// The end: every place answered, every release given, every deadline past.
	k.mu.Lock()
	k.holdPlaces, k.refuseCode = false, ""
	k.mu.Unlock()
	for _, id := range k.heldIDs() {
		k.answerHeld(id, nil)
	}
	k.mu.Lock()
	var heldIDs []string
	for id := range k.holdRel {
		heldIDs = append(heldIDs, id)
	}
	k.mu.Unlock()
	for _, id := range heldIDs {
		k.unhold(id)
	}
	last := time.Now()
	for _, d := range deadlines {
		if d.After(last) {
			last = d
		}
	}
	// sleep-ok: past every take's deadline and the second it may be answered in
	time.Sleep(time.Until(last) + 1500*time.Millisecond)
	readTold()
	assigns.Wait()
	_ = pool.Status()
	checkKeeper(steps)
	for until := time.Now().Add(5 * time.Second); ; {
		var ending []PoolRunner
		for _, r := range pool.Runners() {
			if r.State == "tainted" || r.State == "retiring" || r.State == "refused" {
				ending = append(ending, r)
			}
		}
		if len(ending) == 0 {
			break
		}
		if time.Now().After(until) {
			t.Fatalf("runners still being ended once every release was given: %+v", ending)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded poll of the pool's runners
	}

	recMu.Lock()
	allTold := append([]ordersTold(nil), told...)
	allIns := append([]ordersIn(nil), ins...)
	recMu.Unlock()
	k.mu.Lock()
	cross, runs, pastUids := append([]string(nil), k.cross...), k.runs, k.pastUids
	k.mu.Unlock()
	if len(cross) > 0 {
		t.Fatalf("the keeper saw a place run for two athanors: %v", cross)
	}
	if pastUids > 0 {
		t.Fatalf("the pool asked %d spawns past the keeper's uids", pastUids)
	}
	if runs == 0 {
		t.Fatal("no run assign reached the keeper: the keeper's check of athanors checked nothing")
	}

	answers := map[any]int{}
	given := map[string]string{}
	sinceTaken := map[string][]PoolEvent{}
	takeSeq := map[any]int{}
	for _, in := range allIns {
		if in.take != nil {
			takeSeq[in.take.Label] = in.seq
		}
	}
	for _, tl := range allTold {
		e := tl.e
		if e.Kind != PoolTaken {
			if e.Runner != nil {
				sinceTaken[e.Runner.ID()] = append(sinceTaken[e.Runner.ID()], e)
			}
			continue
		}
		answers[e.Label]++
		if late := tl.at.Sub(deadlines[e.Label]); late > time.Second {
			t.Errorf("take %v answered %v past its deadline (%v)", e.Label, late, e.Err)
		}
		if e.Runner == nil {
			continue
		}
		id, ath := e.Runner.ID(), athanorOf[e.Label]
		if was, ok := given[id]; ok {
			if was != ath {
				t.Fatalf("runner %s given for %q, then for %q", id, was, ath)
			}
			var end *PoolEvent
			for i := range sinceTaken[id] {
				if sinceTaken[id][i].Kind != PoolChild {
					end = &sinceTaken[id][i]
					break
				}
			}
			if end == nil || end.Kind != PoolComplete || !end.Message.(runnerwire.Complete).Clean {
				t.Fatalf("runner %s given again after %v", id, sinceTaken[id])
			}
			for _, in := range allIns {
				if in.runner != id || in.seq > takeSeq[e.Label] {
					continue
				}
				switch in.kind {
				case RunnerClosed, RunnerExited, RunnerFailed, RunnerRefused, RunnerWatched, RunnerReleased:
					t.Fatalf("runner %s given for take %v after the pool heard it %s", id, e.Label, handleEventNames[in.kind])
				case RunnerMessage:
					if _, exit := in.msg.(runnerwire.Exit); exit {
						t.Fatalf("runner %s given after its exit frame", id)
					}
				}
			}
		}
		given[id] = ath
		sinceTaken[id] = nil
	}
	for label := range athanorOf {
		if answers[label] != 1 {
			t.Errorf("take %v answered %d times", label, answers[label])
		}
	}
	for id, evs := range sinceTaken {
		ends := 0
		for _, e := range evs {
			if e.Kind == PoolComplete || e.Kind == PoolExit || e.Kind == PoolGone {
				ends++
			}
		}
		if ends > 1 {
			t.Errorf("runner %s: %d ends told for one subtree: %v", id, ends, evs)
		}
	}
}

// Every data event of a spawn's relay stream is given the owner's word once:
// three handed to a relay that a malformed frame ends, the two behind it
// among them, on 300 handles. (Round one of the review, its P5.)
func TestEveryRelayDataEventIsGivenItsWordOnce(t *testing.T) {
	k := newMemKeeper(1 << 20)
	short := 0
	const n = 300
	for i := range n {
		id := fmt.Sprintf("runner_words_%d", i)
		events := newMailbox[HandleEvent]()
		h := StartHandle(HandleOptions{ID: id, ServiceID: testService, Boot: testBoot, Keeper: k, Command: []string{"x"},
			Owner: events.Put, Relay: RelayOptions{Host: NewHostClient(), Count: count.New(1 << 20)},
			WatchdogGrace: time.Second, Log: &testLog{}})
		until := func(kind HandleEventKind) {
			deadline := time.After(bounded)
			for {
				for _, e := range events.Take() {
					if e.Kind == kind {
						return
					}
				}
				select {
				case <-events.C():
				case <-deadline:
					t.Fatalf("%s told no %s", id, handleEventNames[kind])
				}
			}
		}
		until(RunnerReady)
		s := k.live(id)
		s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamRelay, Data: []byte{0, 0, 0, 2, '[', ']'}})
		s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamRelay, Data: []byte("more")})
		s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamRelay, Data: []byte("more")})
		until(RunnerFailed)
		h.Release(0)
		<-h.Done()
		if out, words := s.dataOut.Load(), s.words.Load(); words != out {
			short++
			if short <= 3 {
				t.Logf("%s: %d data events handed out, %d words given", id, out, words)
			}
		}
	}
	if short > 0 {
		t.Fatalf("%d of %d spawns: a relay data event was not given its word once", short, n)
	}
}

// The same when the handle fails behind the relay's end: a malformed frame
// ends the relay, two chunks follow it, and the runner's next control line
// makes its handle fail, before or after the handle hears of the relay's
// end. Every data event is still given its word once, on 300 handles.
func TestEveryRelayDataEventIsGivenItsWordOnceThoughTheHandleFails(t *testing.T) {
	k := newMemKeeper(1 << 20)
	short := 0
	const n = 300
	for i := range n {
		id := fmt.Sprintf("runner_words_failed_%d", i)
		events := newMailbox[HandleEvent]()
		var once sync.Once
		owner := func(e HandleEvent) {
			if e.Kind == RunnerMessage {
				once.Do(func() { panic("the test's owner") })
			}
			events.Put(e)
		}
		h := StartHandle(HandleOptions{ID: id, ServiceID: testService, Boot: testBoot, Keeper: k, Command: []string{"x"},
			Owner: owner, Relay: RelayOptions{Host: NewHostClient(), Count: count.New(1 << 20)},
			WatchdogGrace: time.Second, Log: &testLog{}})
		deadline := time.After(bounded)
		for ready := false; !ready; {
			select {
			case <-events.C():
			case <-deadline:
				t.Fatalf("%s did not attach", id)
			}
			for _, e := range events.Take() {
				ready = ready || e.Kind == RunnerReady
			}
		}
		s := k.live(id)
		s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamRelay, Data: []byte{0, 0, 0, 2, '[', ']'}})
		s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamRelay, Data: []byte("more")})
		s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamRelay, Data: []byte("more")})
		s.push(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl, Data: ordersLine(runnerwire.Child{ExecutionID: "c", Attempt: "a"})})
		select {
		case <-h.Done():
		case <-time.After(bounded):
			t.Fatalf("%s's handle did not end", id)
		}
		if out, words := s.dataOut.Load(), s.words.Load(); words != out {
			short++
			if short <= 3 {
				t.Logf("%s: %d data events handed out, %d words given", id, out, words)
			}
		}
	}
	if short > 0 {
		t.Fatalf("%d of %d spawns: a relay data event was not given its word once", short, n)
	}
}
