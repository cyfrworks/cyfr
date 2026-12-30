// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"context"
	"fmt"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
)

// The runtime service's runner handles and pool (package runtime) on the
// keeper's own server, for what the keeper itself decides: its room and its
// refusal for room, its ask that an idle runner give way, its release, and
// every end of a runner as the keeper's client tells it. The runners are
// shell scripts in the keeper's runner pool, its control channel on
// descriptor 3 and its relay on 4, as the keeper hands the runner program
// them; the runner program's own behaviour is the runtime package's tagged
// tests'.

const (
	runtimeService = "wrk_4f3c2a1e9d8b7c6a"
	runtimeHome    = "abcdefghijklmnop"
	runtimeBoot    = "boot_01a09fee-2e4f-7a5b-9c6d-7e8f9a0b1c2d"
)

// runtimeLog keeps every line the runtime service logs.
type runtimeLog struct {
	mu    sync.Mutex
	lines []string
}

func (l *runtimeLog) add(level, format string, args ...any) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.lines = append(l.lines, level+": "+fmt.Sprintf(format, args...))
}

func (l *runtimeLog) Info(format string, args ...any)  { l.add("info", format, args...) }
func (l *runtimeLog) Warn(format string, args ...any)  { l.add("warning", format, args...) }
func (l *runtimeLog) Error(format string, args ...any) { l.add("error", format, args...) }

// told keeps what an owner was told, in order, and wakes a waiter.
type told[T any] struct {
	mu   sync.Mutex
	all  []T
	wake chan struct{}
}

func newTold[T any]() *told[T] { return &told[T]{wake: make(chan struct{}, 1)} }

func (o *told[T]) put(e T) {
	o.mu.Lock()
	o.all = append(o.all, e)
	o.mu.Unlock()
	select {
	case o.wake <- struct{}{}:
	default:
	}
}

// until is the first event told that match takes, waited for within a bound
// sized for a loaded runner.
func (o *told[T]) until(t *testing.T, what string, match func(T) bool) T {
	t.Helper()
	deadline := time.After(60 * time.Second)
	for {
		o.mu.Lock()
		for _, e := range o.all {
			if match(e) {
				o.mu.Unlock()
				return e
			}
		}
		o.mu.Unlock()
		select {
		case <-o.wake:
		case <-deadline:
			t.Fatalf("no %s within 60 s; told %v", what, o.snapshot())
		}
	}
}

func (o *told[T]) snapshot() []T {
	o.mu.Lock()
	defer o.mu.Unlock()
	return append([]T(nil), o.all...)
}

// runtimeKeeper is a client keeper, its admission's work W, serving a Go
// runtime role's client.
func runtimeKeeper(t *testing.T, work uint64) *clientKeeper {
	t.Helper()
	ck := newClientKeeper(t, false)
	ck.s.mu.Lock()
	ck.s.ledger = admission.New(work, true)
	ck.s.mu.Unlock()
	return ck
}

// held is whether the keeper holds the place id for the role, and whether
// it has room.
func (ck *clientKeeper) held(id string) (held, admitted bool) {
	ck.s.mu.Lock()
	defer ck.s.mu.Unlock()
	p := ck.c.places[id]
	if p == nil {
		return false, false
	}
	return true, p.entry.Admitted()
}

// waitPlace waits until the keeper's account of the place id is as want
// says (held, admitted), within a bound.
func (ck *clientKeeper) waitPlace(t *testing.T, id string, held, admitted bool) {
	t.Helper()
	deadline := time.Now().Add(60 * time.Second)
	for {
		h, a := ck.held(id)
		if h == held && (!held || a == admitted) {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the keeper's place %s: held %v admitted %v; want held %v admitted %v", id, h, a, held, admitted)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the keeper's own account
	}
}

// floorPlace is the one place the keeper holds for the role, once it has
// room: the warm floor's runner's.
func (ck *clientKeeper) floorPlace(t *testing.T) string {
	t.Helper()
	deadline := time.Now().Add(60 * time.Second)
	for {
		ck.s.mu.Lock()
		var ids []string
		for id, p := range ck.c.places {
			if p.entry.Admitted() {
				ids = append(ids, id)
			}
		}
		ck.s.mu.Unlock()
		if len(ids) == 1 {
			return ids[0]
		}
		if time.Now().After(deadline) {
			t.Fatalf("the keeper holds %v with room; want the floor's one", ids)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the keeper's own account
	}
}

// endedKeeper is the role's keeper until the test ends: then it places and
// spawns nothing more, gives up every place still asked for and releases
// every spawn it made, so no spawn of the test is in flight when the keeper
// under test is ended.
type endedKeeper struct {
	runtime.Keeper
	ctx    context.Context
	cancel context.CancelFunc

	mu     sync.Mutex
	ended  bool
	spawns []runtime.Spawn
}

func (e *endedKeeper) Place(ctx context.Context, req protocol.Request) (runtime.Placed, error) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(e.ctx, cancel)
	defer stop()
	return e.Keeper.Place(ctx, req)
}

func (e *endedKeeper) Spawn(req protocol.Request) (runtime.Spawn, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.ended {
		return nil, context.Canceled
	}
	s, err := e.Keeper.Spawn(req)
	if err == nil {
		e.spawns = append(e.spawns, s)
	}
	return s, err
}

func (e *endedKeeper) end() {
	e.mu.Lock()
	e.ended = true
	spawns := e.spawns
	e.mu.Unlock()
	e.cancel()
	for _, s := range spawns {
		s.Release(0)
	}
}

// emptied waits until the keeper holds no place for the role.
func (ck *clientKeeper) emptied(t *testing.T) {
	t.Helper()
	deadline := time.Now().Add(60 * time.Second)
	for {
		ck.s.mu.Lock()
		n := len(ck.c.places)
		ck.s.mu.Unlock()
		if n == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Errorf("the keeper still holds %d places of the test's", n)
			return
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the keeper's own account
	}
}

// runtimePool is a pool of shell runners running script on ck's keeper. At
// the test's end the pool stops, every runner it placed or spawned is given
// up or released, and the keeper's account of the role is empty.
func runtimePool(t *testing.T, ck *clientKeeper, script string) (*runtime.Pool, *told[runtime.PoolEvent], *runtimeLog) {
	t.Helper()
	heard := newTold[runtime.PoolEvent]()
	log := &runtimeLog{}
	ctx, cancel := context.WithCancel(context.Background())
	keeper := &endedKeeper{Keeper: runtime.Keepers(ck.client)}
	keeper.ctx, keeper.cancel = context.WithCancel(context.Background())
	t.Cleanup(func() {
		cancel()
		keeper.end()
		ck.emptied(t)
	})
	p, err := runtime.StartPool(ctx, runtime.PoolOptions{
		ServiceID: runtimeService, Boot: runtimeBoot, Keeper: keeper,
		Command: []string{"/bin/sh", "-c", script}, Owner: heard.put,
		Relay:         runtime.RelayOptions{Count: count.New(16 << 20)},
		WatchdogGrace: 5 * time.Second, IdleTTL: 15 * time.Minute, Log: log,
	})
	if err != nil {
		t.Fatalf("the pool did not start on the keeper's answer of its pool: %v", err)
	}
	return p, heard, log
}

// take is the runner a take for athanor's execution is given.
func take(t *testing.T, p *runtime.Pool, heard *told[runtime.PoolEvent], athanor, execution string) *runtime.Handle {
	t.Helper()
	athanor = runtimeHome + "/" + athanor
	p.Take(runtime.Take{Athanor: athanor, ExecutionID: execution, Deadline: time.Now().Add(30 * time.Second), Label: execution})
	e := heard.until(t, "the take of "+execution, func(e runtime.PoolEvent) bool { return e.Kind == runtime.PoolTaken && e.Label == execution })
	if e.Err != nil {
		t.Fatalf("the take of %s answered %v", execution, e.Err)
	}
	return e.Runner
}

func goneOf(t *testing.T, heard *told[runtime.PoolEvent], h *runtime.Handle) runtime.Gone {
	t.Helper()
	return heard.until(t, "the end of "+h.ID(), func(e runtime.PoolEvent) bool {
		return e.Kind == runtime.PoolGone && e.Runner == h
	}).Gone
}

// counts waits for the pool's status to count want.
func counts(t *testing.T, p *runtime.Pool, want map[string]uint64) {
	t.Helper()
	deadline := time.Now().Add(60 * time.Second)
	for {
		got := p.Status(runtimeHome).Runners
		if fmt.Sprint(got) == fmt.Sprint(want) {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("the pool counted %v; want %v", got, want)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the pool's counts
	}
}

func runners(fresh, idle, busy, tainted uint64) map[string]uint64 {
	return map[string]uint64{"fresh": fresh, "idle": idle, "busy": busy, "tainted": tainted}
}

const holdRunner = "exec sleep 600"

// A runner beyond the floor finds no room in a pool whose work is the
// floor's and waits for it, as the keeper decides; past the keeper's room
// wait it is refused no_memory, and the start it was given hears the
// refusal with what holds the memory, as the keeper said it. Its place
// leaves the keeper, read by its id.
func TestAPoolRunnerThatFindsNoRoomWaitsAndIsRefusedNoMemoryWithWhatHolds(t *testing.T) {
	clock := clockAt(t, time.Now())
	ck := runtimeKeeper(t, admission.FloorBytes)
	p, heard, _ := runtimePool(t, ck, holdRunner)
	floor := ck.floorPlace(t)
	if a := take(t, p, heard, "ath_a", "exec_a"); a.ID() != floor {
		t.Fatalf("the take got %s, not the floor's %s", a.ID(), floor)
	}
	// The refill behind the take waits for room; the next take is given it.
	b := take(t, p, heard, "ath_b", "exec_b")
	ck.waitPlace(t, b.ID(), true, false)
	clock.advance(admission.RoomWait)
	ck.s.admitTick()
	g := goneOf(t, heard, b)
	if g.Kind != runtime.GoneRefused || g.Refusal.Reason != protocol.CodeNoMemory || g.Refusal.Held["need"] != admission.Allowance(admission.Runner)+admission.RelayBytes {
		t.Fatalf("the start's runner ended %+v (%+v)", g, g.Refusal)
	}
	ck.waitPlace(t, b.ID(), false, false)
	if st := p.Status(runtimeHome); st.Runners["busy"] != 1 || st.Runners["tainted"] != 0 || st.Refusal != nil {
		t.Fatalf("the pool's status is %+v", st)
	}
}

// keptRunner answers each line its service writes with a clean complete, so
// an assigned subtree completes at once.
func keptRunner(execution string) string {
	line, _ := runnerwire.Encode(runnerwire.Complete{ExecutionID: execution, Clean: true})
	return `while IFS= read -r line <&3; do printf '%s' '` + strings.TrimSuffix(string(line), "\n") + `
' >&3; done; exec sleep 600`
}

// The keeper asks the runtime's runner kept for an athanor to give way to
// another role's start that finds no room: the pool releases it, and the
// start is placed in its room.
func TestTheKeepersAskThatAKeptRunnerGiveWayReleasesItAndThePlaceWaitingIsAdmitted(t *testing.T) {
	work := admission.FloorBytes + admission.Allowance(admission.Session) + admission.RelayBytes
	ck := runtimeKeeper(t, work)
	host := runtimetest.Start(t)
	host.Home = runtimeHome
	attempt := host.Attempt(runtimetest.AttemptOptions{Service: runtimeService, Boot: runtimeBoot, AthanorID: "ath_a"})
	p, heard, _ := runtimePool(t, ck, keptRunner(attempt.Assignment.ExecutionID))
	o := runtime.NewOpening(t.Context(), host.Home, host.Of(), host.Key(runtimeService).Worker(), nil)
	floor := ck.floorPlace(t)
	a := take(t, p, heard, "ath_a", attempt.Assignment.ExecutionID)
	if a.ID() != floor {
		t.Fatalf("the take got %s, not the floor's %s", a.ID(), floor)
	}
	if err := a.Assign(runtime.Work{Assignment: attempt.Assignment, Input: attempt.Input, Keys: attempt.Keys,
		Opening: o, Deadline: time.Now().Add(30 * time.Second)}); err != nil {
		t.Fatalf("the assign answered %v", err)
	}
	heard.until(t, "the completion", func(e runtime.PoolEvent) bool { return e.Kind == runtime.PoolComplete && e.Runner == a })
	counts(t, p, runners(1, 1, 0, 0))
	ck.s.mu.Lock()
	whose := ck.c.places[a.ID()].whose
	ck.s.mu.Unlock()
	if whose.Kind != protocol.KindWarm || whose.Athanor != host.ID("ath_a") {
		t.Fatalf("the kept runner's place is %+v", whose)
	}

	backends := served(t, ck.s, "backends", func(channel *os.File) *client {
		c := testClient(channel, pool.Spec{Name: "backends", Reach: pool.ReachRouted}, Account{})
		c.role.spec.Name, c.role.spec.Floor = "backends", false
		return c
	})
	backends.write(t, placeLine("p1", "program", "ath_c", ""))
	backends.expect(t, protocol.NewPlaced("p1", limitsOf(protocol.KindProgram, work, admission.Processors[admission.Runner]).MemoryBytes))
	ck.waitPlace(t, a.ID(), false, false)
	counts(t, p, runners(1, 0, 0, 0))
}

// A runner tainted while its place waits for the keeper's room gives the
// place up at once: it leaves the keeper's queue, read by its id, and the
// pool; and a runner the pool ends is held until the keeper's release, then
// its place is gone.
func TestATaintedRunnerGivesUpItsWaitingPlaceAtOnceAndAReleasedOneLeavesWithItsPlace(t *testing.T) {
	ck := runtimeKeeper(t, admission.FloorBytes)
	p, heard, _ := runtimePool(t, ck, holdRunner)
	floor := ck.floorPlace(t)
	a := take(t, p, heard, "ath_a", "exec_a")
	if a.ID() != floor {
		t.Fatalf("the take got %s, not the floor's %s", a.ID(), floor)
	}
	b := take(t, p, heard, "ath_b", "exec_b")
	ck.waitPlace(t, b.ID(), true, false)
	p.Taint(b.ID(), 0, "exec_b")
	ck.waitPlace(t, b.ID(), false, false)
	if g := goneOf(t, heard, b); g.Kind != runtime.GoneReleased {
		t.Fatalf("the waiting runner ended %+v", g)
	}

	ck.waitPlace(t, a.ID(), true, true)
	p.Taint(a.ID(), 0, "exec_a")
	if g := goneOf(t, heard, a); g.Kind != runtime.GoneExited || g.Exit.Signal == nil {
		t.Fatalf("the released runner ended %+v", g)
	}
	ck.waitPlace(t, a.ID(), false, false)
}

// onWord has a runner wait for the test's word on its control channel (a
// cancel_child, word), so it ends only once its relay has attached.
const onWord = `IFS= read -r line <&3; `

func word(h *runtime.Handle) { h.CancelChild("exec_word") }

// Every end of a runner a handle tells, on the keeper's own server: each in
// the order the handle's table gives, once, its place gone from the keeper
// once it is released. The keeper's client tells a runner's exit only once
// its connection has ended, after its control channel's end, so the
// handle's hold of an exit for its channel (controlDrain) never applies
// here: the runner whose child holds the channel two seconds past the
// leader's exit is told closed before exited.
func TestEveryEndOfAHandleOnTheKeepersOwnServer(t *testing.T) {
	ck := runtimeKeeper(t, 64<<30)
	cases := []struct {
		name, script string
		// end is what the test does once the runner attached.
		end  func(h *runtime.Handle)
		want []runtime.HandleEventKind
		// released is whether the end releases the runner unasked; else the
		// test releases it once want was told.
		released bool
	}{
		{name: "the runner dies", script: onWord + `exit 3`, end: word,
			want: []runtime.HandleEventKind{runtime.RunnerClosed, runtime.RunnerExited}},
		{name: "its child would hold the channel past the leader's exit", script: onWord + `(sleep 2) & exit 3`, end: word,
			want: []runtime.HandleEventKind{runtime.RunnerClosed, runtime.RunnerExited}},
		{name: "a kill", script: holdRunner, end: func(h *runtime.Handle) { h.Release(0) },
			want: []runtime.HandleEventKind{runtime.RunnerClosed, runtime.RunnerExited, runtime.RunnerReleased}, released: true},
		{name: "the control channel ends while the runner lives", script: onWord + `exec 3<&- 3>&-; exec sleep 600`, end: word,
			want: []runtime.HandleEventKind{runtime.RunnerClosed}},
		{name: "the relay ends abnormally", script: onWord + `printf '\000\000\000\002[]' >&4; exec sleep 600`, end: word,
			want: []runtime.HandleEventKind{runtime.RunnerFailed}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			heard := newTold[runtime.HandleEvent]()
			id := "runner_" + randomHex(8)
			h := runtime.StartHandle(runtime.HandleOptions{ID: id, ServiceID: runtimeService, Boot: runtimeBoot,
				Keeper: runtime.Keepers(ck.client), Command: []string{"/bin/sh", "-c", c.script}, Owner: heard.put,
				Relay: runtime.RelayOptions{Count: count.New(16 << 20)},
				Log:   &runtimeLog{}, WatchdogGrace: 5 * time.Second})
			heard.until(t, "the attach", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerReady })
			if c.end != nil {
				c.end(h)
			}
			last := c.want[len(c.want)-1]
			heard.until(t, "the end", func(e runtime.HandleEvent) bool { return e.Kind == last })
			if !c.released {
				h.Release(0)
			}
			heard.until(t, "the release", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerReleased })
			<-h.Done()
			var ends []runtime.HandleEventKind
			for _, e := range heard.snapshot() {
				if e.Kind != runtime.RunnerPlaced && e.Kind != runtime.RunnerReady && (len(ends) < len(c.want) || e.Kind == runtime.RunnerReleased) {
					ends = append(ends, e.Kind)
				}
			}
			if len(ends) < len(c.want) || !slices.Equal(ends[:len(c.want)], c.want) {
				t.Fatalf("the handle told %v; want %v first", ends, c.want)
			}
			if n := slices.Index(ends, runtime.RunnerReleased); n != len(ends)-1 {
				t.Fatalf("the handle told %v; want its release once, last", ends)
			}
			ck.waitPlace(t, id, false, false)
		})
	}

	t.Run("the handle's own panic", func(t *testing.T) {
		heard := newTold[runtime.HandleEvent]()
		var once sync.Once
		owner := func(e runtime.HandleEvent) {
			if e.Kind == runtime.RunnerReady {
				once.Do(func() { panic("the handle's own failure") })
			}
			heard.put(e)
		}
		id := "runner_" + randomHex(8)
		h := runtime.StartHandle(runtime.HandleOptions{ID: id, ServiceID: runtimeService, Boot: runtimeBoot,
			Keeper: runtime.Keepers(ck.client), Command: []string{"/bin/sh", "-c", holdRunner}, Owner: owner,
			Relay: runtime.RelayOptions{Count: count.New(16 << 20)},
			Log:   &runtimeLog{}, WatchdogGrace: 5 * time.Second})
		heard.until(t, "the failure", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerFailed })
		heard.until(t, "the release", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerReleased })
		<-h.Done()
		ck.waitPlace(t, id, false, false)
	})

	t.Run("the keeper's channel lost", func(t *testing.T) {
		heard := newTold[runtime.HandleEvent]()
		id := "runner_" + randomHex(8)
		h := runtime.StartHandle(runtime.HandleOptions{ID: id, ServiceID: runtimeService, Boot: runtimeBoot,
			Keeper: runtime.Keepers(ck.client), Command: []string{"/bin/sh", "-c", holdRunner}, Owner: heard.put,
			Relay: runtime.RelayOptions{Count: count.New(16 << 20)},
			Log:   &runtimeLog{}, WatchdogGrace: 5 * time.Second})
		heard.until(t, "the attach", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerReady })
		ck.client.Close()
		failed := heard.until(t, "the failure", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerFailed })
		if failed.Err != keeperclient.ErrChannelLost {
			t.Fatalf("the handle failed with %v", failed.Err)
		}
		<-h.Done()
		for _, e := range heard.snapshot() {
			if e.Kind == runtime.RunnerReleased {
				t.Fatal("a runner whose keeper's channel was lost was told released")
			}
		}
	})
}

// slowRelayEnd is a runtime log whose warning of a relay written before its
// assignment takes a while, so the chunks behind the one that ends the relay
// reach an ending relay; it widens a window that is there without it.
type slowRelayEnd struct{ runtimeLog }

func (l *slowRelayEnd) Warn(format string, args ...any) {
	if strings.Contains(format, "wrote on its relay before its assignment") {
		time.Sleep(300 * time.Millisecond) // sleep-ok: widens the window between the relay's word for a chunk and its end
	}
	l.runtimeLog.Warn(format, args...)
}

// A runner whose relay ends while it goes on writing on it is released once
// asked, on the keeper's own server, its place gone: every chunk handed to
// the relay was given its word, so the client never closes the connection
// at its drain bound, losing what it had not read. (Round one of the
// review, its P4.)
func TestARunnerWhoseRelayEndsWhileItWritesOnItIsReleasedOnTheKeeper(t *testing.T) {
	ck := runtimeKeeper(t, 64<<30)
	heard := newTold[runtime.HandleEvent]()
	id := "runner_" + randomHex(8)
	script := onWord + `printf x >&4; while :; do printf yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy >&4 || exit 0; done`
	h := runtime.StartHandle(runtime.HandleOptions{ID: id, ServiceID: runtimeService, Boot: runtimeBoot,
		Keeper: runtime.Keepers(ck.client), Command: []string{"/bin/sh", "-c", script}, Owner: heard.put,
		Relay: runtime.RelayOptions{Count: count.New(16 << 20)},
		Log:   &slowRelayEnd{}, WatchdogGrace: 5 * time.Second})
	heard.until(t, "the attach", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerReady })
	word(h)
	heard.until(t, "the failure", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerFailed })
	h.Release(0)
	heard.until(t, "the release", func(e runtime.HandleEvent) bool { return e.Kind == runtime.RunnerReleased })
	<-h.Done()
	ck.waitPlace(t, id, false, false)
	if lost := ck.log.String(); strings.Contains(lost, "took nothing of what it was told") {
		t.Fatalf("the client closed the runner's connection at its drain bound: %s", lost)
	}
}
