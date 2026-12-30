// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
)

// The pool's own timings, which no wire carries.
const (
	// retireBound is how long past a release's grace the pool waits for the
	// keeper to retire a runner before it says the runner is unretired.
	retireBound = 10 * time.Second
	// refillBackoff is how long the pool waits to refill after a runner's
	// end, and its first wait to try a runner again while the keeper
	// refuses runners.
	refillBackoff = time.Second
	// maxBackoff is the longest of those waits, which double from
	// refillBackoff.
	maxBackoff = 30 * time.Second
	// poolAskWait is how long the pool waits for the keeper's answer to its
	// runner pool's size, the keeper client's bound for a pool.
	poolAskWait = 5 * time.Second
)

// PoolOptions are what a pool is started with.
type PoolOptions struct {
	// ServiceID and Boot are the worker service and boot its runners
	// present from.
	ServiceID, Boot string
	// Keeper runs its runners.
	Keeper Keeper
	// Command is the program each runner runs, RunnerCommand when empty.
	Command []string
	// Owner hears every take's answer and what each runner it was given
	// does (PoolEvent), in the order the pool decided them; it must not
	// block or panic: a mailbox's Put.
	Owner func(PoolEvent)
	// Events takes each operator event a runner forwards, with the opening
	// that started what it is of; it must not block or panic.
	Events func(*Opening, runnerwire.Event)
	// WatchdogGrace is each handle's watch's grace.
	WatchdogGrace time.Duration
	// IdleTTL is how long a runner kept idle for its athanor stays
	// (LOCUS_RUNTIME_IDLE_TTL_MS).
	IdleTTL time.Duration
	// Log is the service's log.
	Log Logger
	// Shared is what each runner's relay has a part in with the service.
	Shared *Shared

	// The tests' own: the retirement bound (retireBound when 0), the clock
	// an idle runner's time is read on (time.Now when nil), and what shapes
	// each runner's handle options.
	retireBound time.Duration
	clock       func() time.Time
	handle      func(*HandleOptions)
}

// Take asks the pool for a runner for a subtree of Athanor running
// ExecutionID, by Deadline; its answer reaches the owner as a PoolTaken
// event carrying Label.
type Take struct {
	Athanor, ExecutionID string
	Deadline             time.Time
	Label                any
}

// PoolEventKind is what a PoolEvent says.
type PoolEventKind int

const (
	// PoolTaken answers a take: Runner, or Err (ErrPastDeadline,
	// ErrWithdrawn, ErrNoAthanor, *KeeperRefused, *SpawnFailed).
	PoolTaken PoolEventKind = iota + 1
	// PoolChild: the runner started a child (Message, a runnerwire.Child).
	PoolChild
	// PoolComplete: the runner completed its subtree (Message, a
	// runnerwire.Complete).
	PoolComplete
	// PoolExit: the runner said it exits (Message, a runnerwire.Exit).
	PoolExit
	// PoolGone: the runner ended holding its subtree (Gone).
	PoolGone
)

var poolEventNames = map[PoolEventKind]string{
	PoolTaken: "taken", PoolChild: "child", PoolComplete: "complete", PoolExit: "exit", PoolGone: "gone",
}

// PoolEvent is one thing the pool tells its owner: a take's answer, or what
// a runner it gave the owner does with the subtree it was given for. Of a
// runner's subtree the first of its complete, its exit and its end is told,
// and nothing after it until the runner is taken again. It formats as its
// kind and the runner's id alone.
type PoolEvent struct {
	Kind    PoolEventKind
	Runner  *Handle
	Label   any
	Err     error
	Message runnerwire.Message
	Gone    Gone
}

func (e PoolEvent) String() string {
	id := "none"
	if e.Runner != nil {
		id = e.Runner.ID()
	}
	return "pool: runner " + id + ": " + poolEventNames[e.Kind]
}

// Format is String under every verb.
func (e PoolEvent) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, e.String()) }

// GoneKind is how a runner ended holding its subtree.
type GoneKind int

const (
	// GoneRefused: the keeper refused it (Refusal).
	GoneRefused GoneKind = iota + 1
	// GoneExited: its process ended (Exit, with the memory limit that ended
	// it, if one did).
	GoneExited
	// GoneClosed: its control channel closed and the keeper released it
	// with no exit told.
	GoneClosed
	// GoneFailed: its handle could not go on with it (Err): a protocol
	// failure, its relay's, a write's, the keeper's channel lost, the
	// handle's own panic, or a clean completion whose place the keeper did
	// not make warm again.
	GoneFailed
	// GoneUnretired: the keeper had not retired it within the retirement
	// bound; the pool holds it until the keeper does.
	GoneUnretired
	// GoneReleased: it was released with nothing else of its end told: its
	// place, given up while it waited for room, never spawned.
	GoneReleased
)

// Gone is why a runner ended holding its subtree.
type Gone struct {
	Kind    GoneKind
	Refusal *workerapi.Refusal
	Exit    *protocol.Exited
	Err     error
}

// ErrPastDeadline answers a take whose deadline passed before a runner
// could be given it.
var ErrPastDeadline = errors.New("runtime: no runner by the start's deadline")

// ErrWithdrawn answers a take withdrawn while it waited (Pool.Withdraw).
var ErrWithdrawn = errors.New("runtime: the start was withdrawn")

// ErrNoAthanor answers a take that names no athanor: reuse is keyed on it.
var ErrNoAthanor = errors.New("runtime: the take names no athanor")

// KeeperRefused answers a take whose own runner, or the runner spawned ahead
// it waited on, the keeper refused, with the keeper's account of why; and a
// take that finds every uid held by runners at work, or by runners other
// takes wait on, with the keeper's refusal of a spawn for want of a uid.
type KeeperRefused struct{ Refusal workerapi.Refusal }

func (r *KeeperRefused) Error() string {
	return "runtime: the keeper refused the runner (" + r.Refusal.Reason + ")"
}

// SpawnFailed answers a take whose own runner failed before it attached.
type SpawnFailed struct{ Err error }

func (f *SpawnFailed) Error() string {
	return "runtime: the runner failed before it attached: " + f.Err.Error()
}

func (f *SpawnFailed) Unwrap() error { return f.Err }

// PoolStatus is the pool's part of a worker service's status: its runners
// counted by state (workerapi.RunnerStates), the memory bound the keeper
// last placed a runner with (0 before any, and from a keeper that applies
// none), and the keeper's refusal while it refuses runners.
type PoolStatus struct {
	Runners     map[string]uint64
	MemoryBytes uint64
	Refusal     *workerapi.Refusal
}

// Pool is the service's runners, each a handle on one runner of the
// keeper's, in the four states a status counts:
//
//   - fresh: spawned ahead, or spawning, and never assigned: it is no
//     athanor's. The pool keeps the warm floor's (admission.FloorRunners)
//     on uids that are free.
//   - idle: completed a subtree cleanly for one athanor, and kept up to the
//     idle time for that athanor's next subtree only, giving way before then
//     when the keeper asks for its memory or a spawn needs its uid.
//   - busy: given to its owner for a subtree.
//   - tainted: being ended, or refused once the keeper made it; never given
//     out again, and held until the keeper releases it.
//
// One goroutine holds its state; the methods ask it and never wait on it,
// but Status. A take is given an idle runner of its own athanor first, a
// fresh one otherwise, spawning one when none is ready, and the pool refills
// behind it. A clean completion makes the runner idle for the athanor it ran;
// anything else taints it, released through its handle at once.
//
// A runner leaves the pool only once its handle tells it released, or once
// the keeper refused it having made nothing of it: what it holds, its uid and
// its place, is given back on the keeper's word alone. A runner the keeper
// has not retired within its release's grace and the retirement bound is
// said so once and held. A handle that ends with neither (the keeper's
// channel lost) leaves its runner held: the role ends then.
//
// Uids: every runner the pool holds holds one of the keeper's runner pool's
// uids, or will once spawned, until its release, and the pool asks no spawn
// past them. The warm floor takes only a free uid: while a uid is free, one
// fresh runner stands ready for a new athanor; with every uid held by kept
// runners there is none, and no kept runner gives way for it, so as many
// athanors as there are uids keep their runners. A take that needs a spawn
// while every uid is held waits for one: that of a runner already being ended
// that no take waits on yet, or else of the oldest kept runner, which is
// released for it; a new athanor's start then waits for that retirement and
// its own spawn. A busy or fresh runner never gives way for a uid. A take that finds every uid held, and a runner spawned ahead while the
// keeper refuses runners that no take waits on yet, waits on that spawn's
// own answer as on its own. One that finds every uid held by runners at work,
// or by runners being ended or spawned that other takes wait on, is answered
// at once with the refusal the keeper gives a spawn for want of a uid
// (capacity). The pool asks the keeper its uids once, as it starts: a keeper
// with fewer free than the pool counts, one quarantined because something
// under it outlived its retirement, refuses a spawn the pool asks for
// capacity, which may follow its take's answer, and is then that runner's
// end.
//
// A keeper that refuses runners: a runner refused having made nothing leaves
// at once; one refused for room (no_memory) that a take was given or waits on
// is that take's alone, and the pool remembers nothing of it. Any other
// refusal is remembered (Status), and the pool then spawns one runner at a
// time, after a wait that doubles from refillBackoff to maxBackoff, while
// each take no fresh or idle runner serves waits by its deadline for its own
// spawn's answer. One refused after the keeper made something of it is held,
// refused, among the runners spawned ahead until its release. The first
// runner that attaches ends the refusal, and so does the release of any
// runner but one so refused.
type Pool struct {
	box  *mailbox[poolMsg]
	done chan struct{}
}

type poolMsg struct {
	event    *HandleEvent
	take     *Take
	taint    *taintCmd
	withdraw *string
	cancel   *cancelCmd
	retire   *retiral
	status   *statusAsk
	timer    *poolTimer
	// control is the test build's (pool_directlaunch.go), run on the
	// pool's goroutine; nothing in the shipped binary sends one.
	control func(*poolState)
}

type taintCmd struct {
	runner      string
	graceMs     int64
	executionID string
}

// retiral is every runner of one home's being ended; done closes once none
// that was the home's as it was asked is left.
type retiral struct {
	home string
	left map[*pooled]bool
	done chan struct{}
}

type statusAsk struct {
	home  string
	reply chan PoolStatus
}

type cancelCmd struct {
	home        string // for every busy runner of its
	runner      string // for one, "" for every one
	executionID string
}

type timerKind int

const (
	idleDue timerKind = iota + 1
	retireDue
	takeDue
	refillDue
)

type poolTimer struct {
	kind   timerKind
	runner string
	seq    int
}

// StartPool asks the keeper for its runner pool's size, the pool's uid
// budget, and starts the pool, which spawns the warm floor's runners at
// once. A keeper that refuses the ask, does not answer it within
// poolAskWait, or a context that ends first, starts no pool. The pool ends
// with ctx.
func StartPool(ctx context.Context, o PoolOptions) (*Pool, error) {
	ask, cancel := context.WithTimeout(ctx, poolAskWait)
	reply, err := o.Keeper.Ask(ask, protocol.Request{Type: protocol.TypePool, Pool: RunnerPool})
	cancel()
	if err != nil {
		return nil, fmt.Errorf("runtime: the keeper's %s pool: %w", RunnerPool, err)
	}
	size, ok := reply.(protocol.PoolReply)
	if !ok {
		return nil, fmt.Errorf("runtime: the keeper answered its %s pool with another reply", RunnerPool)
	}
	if o.retireBound == 0 {
		o.retireBound = retireBound
	}
	if o.clock == nil {
		o.clock = time.Now
	}
	p := &Pool{box: newMailbox[poolMsg](), done: make(chan struct{})}
	s := &poolState{p: p, o: o, ctx: ctx, uids: size.Size, backoff: refillBackoff}
	go s.run()
	return p, nil
}

// Take asks for a runner for t; its answer reaches the owner.
func (p *Pool) Take(t Take) { p.box.Put(poolMsg{take: &t}) }

// Taint ends the runner named, with graceMs to report what it holds, while it
// runs the subtree of executionID: a runner that has completed it, or been
// taken for another since, is left alone.
func (p *Pool) Taint(runner string, graceMs int64, executionID string) {
	p.box.Put(poolMsg{taint: &taintCmd{runner: runner, graceMs: graceMs, executionID: executionID}})
}

// Withdraw answers ErrWithdrawn to the take that waits for executionID, if
// one does; the runner spawned for it, while its place still waits, has the
// place given up.
func (p *Pool) Withdraw(executionID string) { p.box.Put(poolMsg{withdraw: &executionID}) }

// CancelChild sends every busy runner of home's a cancel_child for
// executionID.
func (p *Pool) CancelChild(home, executionID string) {
	p.box.Put(poolMsg{cancel: &cancelCmd{home: home, executionID: executionID}})
}

// CancelChildOf sends the runner named, if it is busy, a cancel_child for
// executionID.
func (p *Pool) CancelChildOf(runner, executionID string) {
	p.box.Put(poolMsg{cancel: &cancelCmd{runner: runner, executionID: executionID}})
}

// Retire ends every runner that is home's with no grace, idle ones among
// them, and closes what it answers once the keeper released each: nothing of
// what the home ran is left then, or the pool has ended and all of it ends
// with the role. A take of the home's that waits is answered
// ErrWithdrawn; the home's service asks for no other meanwhile.
func (p *Pool) Retire(home string) <-chan struct{} {
	r := &retiral{home: home, left: map[*pooled]bool{}, done: make(chan struct{})}
	p.box.Put(poolMsg{retire: r})
	return r.done
}

// Status is the pool's part of the service's status as home has it: its own
// runners, and the fresh ones, which are nobody's yet. A pool that has ended
// answers nothing counted.
func (p *Pool) Status(home string) PoolStatus {
	reply := make(chan PoolStatus, 1)
	p.box.Put(poolMsg{status: &statusAsk{home: home, reply: reply}})
	select {
	case st := <-reply:
		return st
	case <-p.done:
		return PoolStatus{Runners: countedByState(nil, "", false)}
	}
}

// runnerState is a runner's state in the pool: the four a status counts,
// spawning counted fresh while no refusal stands, and three of being ended,
// counted tainted.
type runnerState int

const (
	spawning runnerState = iota + 1
	fresh
	idle
	busy
	tainted  // being ended: unclean, killed, closed, failed or exited
	retiring // released at rest: idle or fresh, holding no work
	refused  // refused once the keeper made it, its release following
)

// pooled is one runner the pool holds.
type pooled struct {
	h     *Handle
	id    string
	state runnerState
	// athanor is the athanor it was last given for: an idle runner is that
	// athanor's alone.
	athanor string
	// execution is the subtree its owner was told it runs, "" once the
	// subtree's end was told.
	execution string
	keptAt    time.Time // when it was last kept idle, on the pool's clock
	closed    bool      // its control channel closed
	placed    bool      // the keeper placed it: it no longer waits for room
	waiter    *waiter   // the take that waits on it: on its spawn, or for its uid
}

// waiter is a take that waits on a runner: on its spawn while it spawns (the
// pool remembers a refusal), or for its uid while it is being ended.
type waiter struct {
	take  Take
	seq   int
	timer *time.Timer
}

// poolState is the pool's goroutine's own.
type poolState struct {
	p   *Pool
	o   PoolOptions
	ctx context.Context
	// shared is what its runners' relays share.

	uids     int
	runners  []*pooled // in the order they were spawned
	retirals []*retiral
	memory   uint64
	refusal  *workerapi.Refusal
	backoff  time.Duration
	seq      int
	refillAt int // the one refill timer's seq, 0 for none scheduled

	// notStarted says NotStartedLine was logged in a run of refusals that
	// no runner's attach has ended yet.
	notStarted bool
}

func (s *poolState) run() {
	defer func() {
		close(s.p.done)
		// Nobody is left to end any runner: whoever waits for that waits for
		// the pool's own end.
		for _, r := range s.retirals {
			close(r.done)
		}
	}()
	s.refill()
	for {
		select {
		case <-s.p.box.C():
			for _, m := range s.p.box.Take() {
				s.handle(m)
			}
		case <-s.ctx.Done():
			return
		}
	}
}

func (s *poolState) handle(m poolMsg) {
	switch {
	case m.event != nil:
		s.onEvent(*m.event)
	case m.take != nil:
		s.takeFor(*m.take)
	case m.taint != nil:
		if r := s.find(m.taint.runner); r != nil && r.execution != "" && r.execution == m.taint.executionID {
			s.taint(r, m.taint.graceMs)
		}
	case m.withdraw != nil:
		s.withdraw(*m.withdraw)
	case m.cancel != nil:
		for _, r := range s.runners {
			if r.state == busy && (m.cancel.runner == r.id || m.cancel.runner == "" && isOf(m.cancel.home, r.athanor)) {
				r.h.CancelChild(m.cancel.executionID)
			}
		}
	case m.retire != nil:
		s.retire(m.retire)
	case m.status != nil:
		st := PoolStatus{Runners: countedByState(s.runners, m.status.home, s.refusal == nil), MemoryBytes: s.memory}
		if s.refusal != nil {
			refusal := *s.refusal
			st.Refusal = &refusal
		}
		m.status.reply <- st
	case m.timer != nil:
		s.onTimer(*m.timer)
	case m.control != nil:
		m.control(s)
	}
}

// countedByState is the runners of home and those of no home yet, counted by
// the states a status names: one still spawning is fresh while a take could
// be given it, and every runner being ended or refused once made is tainted.
func countedByState(runners []*pooled, home string, spawningFresh bool) map[string]uint64 {
	counts := map[string]uint64{"fresh": 0, "idle": 0, "busy": 0, "tainted": 0}
	for _, r := range runners {
		if r.athanor != "" && !isOf(home, r.athanor) {
			continue
		}
		switch r.state {
		case fresh:
			counts["fresh"]++
		case spawning:
			if spawningFresh {
				counts["fresh"]++
			}
		case idle:
			counts["idle"]++
		case busy:
			counts["busy"]++
		case tainted, retiring, refused:
			counts["tainted"]++
		}
	}
	return counts
}

// isOf is whether id is one that home gave.
func isOf(home, id string) bool { return strings.HasPrefix(id, home+"/") }

func (s *poolState) find(id string) *pooled {
	for _, r := range s.runners {
		if r.id == id {
			return r
		}
	}
	return nil
}

func (s *poolState) forget(r *pooled) {
	for i, other := range s.runners {
		if other == r {
			s.runners = append(s.runners[:i:i], s.runners[i+1:]...)
			s.left(r)
			return
		}
	}
}

// put is every handle's Owner: a mailbox's Put, which cannot block or panic,
// so nothing of the pool runs on a handle's goroutine.
func (s *poolState) put(e HandleEvent) { s.p.box.Put(poolMsg{event: &e}) }

// after puts t to the pool once d has passed.
func (s *poolState) after(d time.Duration, t poolTimer) *time.Timer {
	box := s.p.box
	return time.AfterFunc(max(d, 0), func() { box.Put(poolMsg{timer: &t}) })
}

func (s *poolState) next() int {
	s.seq++
	return s.seq
}

// tell tells the owner e.
func (s *poolState) tell(e PoolEvent) {
	if s.o.Owner != nil {
		s.o.Owner(e)
	}
}

// told tells r's owner e as the end of r's subtree: the first of its
// complete, its exit and its end is told, and nothing after it.
func (s *poolState) told(r *pooled, e PoolEvent) {
	if r.execution == "" {
		return
	}
	e.Runner = r.h
	s.tell(e)
	r.execution = ""
}

// ---------------------------------------------------------------------------
// What a runner's handle tells
// ---------------------------------------------------------------------------

func (s *poolState) onEvent(e HandleEvent) {
	r := s.find(e.Handle.ID())
	if r == nil {
		return
	}
	switch e.Kind {
	case RunnerPlaced:
		r.placed = true
		s.memory = e.MemoryBytes
	case RunnerGiveWay:
		s.giveWay(r)
	default:
		if r.state == spawning && r.waiter != nil {
			s.waited(r, e)
			return
		}
		s.on(r, e, false)
	}
}

// giveWay is the keeper's ask that r give way to a place waiting for room:
// an idle runner goes, and a fresh one only while another stays for the
// floor; a taken, spawning or ending one is left alone, and the keeper asks
// again if it is still short.
func (s *poolState) giveWay(r *pooled) {
	switch r.state {
	case idle:
		s.retireResting(r)
		s.refill()
	case fresh:
		n := 0
		for _, other := range s.runners {
			if other.state == fresh {
				n++
			}
		}
		if n > admission.FloorRunners {
			s.retireResting(r)
			s.refill()
		}
	}
}

// waited is e of a runner a take waits on the spawn of: the take hears that
// spawn's own answer, the runner once it attached, the keeper's refusal of
// it, or the failure that ended it first. Then e is the pool's as any
// runner's is.
func (s *poolState) waited(r *pooled, e HandleEvent) {
	w := r.waiter
	switch e.Kind {
	case RunnerReady:
		w.timer.Stop()
		r.waiter = nil
		r.state, r.athanor, r.execution = busy, w.take.Athanor, w.take.ExecutionID
		s.tell(PoolEvent{Kind: PoolTaken, Label: w.take.Label, Runner: r.h})
		s.started()
		return
	case RunnerRefused:
		s.answerWaiter(r, &KeeperRefused{Refusal: keeperRefusal(e.Err)})
	default:
		s.answerWaiter(r, &SpawnFailed{Err: spawnFailure(e)})
	}
	s.on(r, e, true)
}

// spawnFailure is why a runner a take waited on ended before it attached.
func spawnFailure(e HandleEvent) error {
	if e.Err != nil {
		return e.Err
	}
	return errors.New("its runner " + handleEventNames[e.Kind] + " before it attached")
}

func (s *poolState) answerWaiter(r *pooled, err error) {
	w := r.waiter
	w.timer.Stop()
	r.waiter = nil
	s.tell(PoolEvent{Kind: PoolTaken, Label: w.take.Label, Err: err})
}

// on is e of r. taken says a take waited on r's spawn until e.
func (s *poolState) on(r *pooled, e HandleEvent, taken bool) {
	switch e.Kind {
	case RunnerReady:
		if r.state == spawning {
			r.state = fresh
		}
		s.started()
	case RunnerRefused:
		s.onRefused(r, e, taken)
	case RunnerMessage:
		s.onMessage(r, e)
	case RunnerClosed:
		// A runner whose channel closed is released at once, its process
		// ending with it; its owner hears its end when that comes: its exit,
		// or its release.
		r.closed = true
		s.taint(r, 0)
	case RunnerExited:
		exit := e.Exit
		s.gone(r, Gone{Kind: GoneExited, Exit: &exit})
	case RunnerFailed:
		s.o.Log.Warn("runner %s: %v", r.id, e.Err)
		s.gone(r, Gone{Kind: GoneFailed, Err: e.Err})
	case RunnerWatched:
		// It held its subtree past the deadline and the grace, and its handle
		// released it: tainted at once, its retirement bound started, never
		// kept again, whatever it says next. Its end is told when it comes.
		s.taint(r, 0)
	case RunnerReleased:
		g := Gone{Kind: GoneReleased}
		if r.closed {
			g.Kind = GoneClosed
		}
		s.told(r, PoolEvent{Kind: PoolGone, Gone: g})
		s.released(r, e.Spawned)
	}
}

// NotStartedLine is the operator's line at error for a runner the keeper
// did not start because the container cannot bound its memory, naming the
// runner and the refusal's message (workerapi.KeeperRefusal): logged once
// for each run of such refusals, which only a runner's attach ends
// (started), not another refusal, nor a release, nor a spawn that ends
// before it attaches.
const NotStartedLine = "runner %s was not started: %s"

// onRefused is the keeper's refusal of r. One it made nothing of leaves the
// pool at once; one it made is the keeper's until its release, and keeps its
// place among the runners ahead until then. A refusal for room of a runner a
// take was given or waited on is that take's alone; any other the pool
// remembers.
func (s *poolState) onRefused(r *pooled, e HandleEvent, taken bool) {
	refusal := keeperRefusal(e.Err)
	if refusal.Reason == protocol.CodeMemoryUnavailable && !s.notStarted {
		s.notStarted = true
		s.o.Log.Error(NotStartedLine, r.id, refusal.Message)
	}
	// A take that waits for the runner's uid makes it taken too: its place
	// refused for room as it was being ended, before its release reached
	// it, is that take's.
	taken = taken || r.execution != "" || r.waiter != nil
	s.told(r, PoolEvent{Kind: PoolGone, Gone: Gone{Kind: GoneRefused, Refusal: &refusal}})
	if e.ReleaseFollows {
		r.state = refused
		s.refused(refusal)
		return
	}
	// Its handle, which outlives a refused place, ends.
	r.h.Release(0)
	s.forget(r)
	if refusal.Reason == protocol.CodeNoMemory && taken {
		s.refillLater(refillBackoff)
	} else {
		s.refused(refusal)
	}
	// A take that waited for the uid of a runner already being ended is
	// taken again now that the uid is free.
	s.resume(r)
}

func (s *poolState) onMessage(r *pooled, e HandleEvent) {
	switch m := e.Message.(type) {
	case runnerwire.Complete:
		s.told(r, PoolEvent{Kind: PoolComplete, Message: m})
		switch {
		case e.Err != nil:
			// A clean completion whose place the keeper did not make warm
			// again: heard as it was, and the runner ends in the same move,
			// never offered.
			s.o.Log.Warn("runner %s: %v", r.id, e.Err)
			s.gone(r, Gone{Kind: GoneFailed, Err: e.Err})
		case r.state != busy:
			// A complete from a runner already being ended is heard, and it
			// stays so.
		case m.Clean:
			// The clock is read before the timer is armed, so the timer never
			// fires before the runner is due by it. The floor is refilled on a
			// uid that is free; no kept runner gives way for it.
			r.state, r.keptAt = idle, s.o.clock()
			s.after(s.o.IdleTTL, poolTimer{kind: idleDue, runner: r.id})
			s.refill()
		default:
			s.taint(r, 0)
		}
	case runnerwire.Child:
		// One heard after the subtree's end was told is the runner's end's.
		if r.execution != "" {
			s.tell(PoolEvent{Kind: PoolChild, Runner: r.h, Message: m})
		}
	case runnerwire.Exit:
		s.told(r, PoolEvent{Kind: PoolExit, Message: m})
		s.taint(r, 0)
	}
}

// gone is r's end: its owner hears why, and the keeper is asked to end what
// is left of it.
func (s *poolState) gone(r *pooled, g Gone) {
	s.told(r, PoolEvent{Kind: PoolGone, Gone: g})
	s.taint(r, 0)
}

func ending(r *pooled) bool { return r.state == tainted || r.state == retiring || r.state == refused }

// released is the keeper's release of r: a take that waited for its uid is
// taken again before the pool fills. A spawn's release frees a uid a refusal
// the pool remembers may have lacked, so the refusal ends and the pool fills
// at once; a runner that never spawned (its place given up) freed no uid,
// and the release of one refused once made frees only what its own refusal
// held: either way the refusal stands.
func (s *poolState) released(r *pooled, spawned bool) {
	s.forget(r)
	if s.refusal != nil && spawned && r.state != refused {
		s.o.Log.Info("a runner's release ends the keeper's refusal")
		s.refusal, s.backoff, s.refillAt = nil, refillBackoff, 0
	}
	s.resume(r)
	s.refill()
}

// refused remembers the keeper's refusal of runners, and backs off.
func (s *poolState) refused(refusal workerapi.Refusal) {
	if s.refusal == nil {
		s.o.Log.Error("the keeper refuses runners (%s); trying one again from %d ms, backing off",
			refusal.Reason, s.backoff.Milliseconds())
	}
	// A status carries no keeper's held.
	refusal.Held = nil
	s.refusal = &refusal
	if s.refillAt == 0 {
		s.refillLater(s.backoff)
		s.backoff = min(s.backoff*2, maxBackoff)
	}
}

// started is a runner attached: a run of refusals ends, a refusal the pool
// remembers with it, and the pool fills.
func (s *poolState) started() {
	s.notStarted = false
	if s.refusal == nil {
		return
	}
	s.o.Log.Info("the keeper starts runners again")
	s.refusal, s.backoff = nil, refillBackoff
	s.refill()
}

// keeperRefusal is the refusal the service holds for the keeper's err
// (workerapi.KeeperRefusal), with what held the memory of a place refused
// for room.
func keeperRefusal(err error) workerapi.Refusal {
	var r *keeperclient.Refusal
	if errors.As(err, &r) {
		var held map[string]any
		if r.Held != nil {
			held = r.Held.Wire()
		}
		return workerapi.KeeperRefusal(r.Code, held)
	}
	return workerapi.KeeperRefusal(refusalOf(err), nil)
}

// ---------------------------------------------------------------------------
// Ending runners
// ---------------------------------------------------------------------------

// taint ends r with graceMs, never to be given out again. A runner whose
// place still waits for room reads no release until the keeper answers, and
// holds its turn in the keeper's queue meanwhile: its handle gives the place
// up at once, and no retirement bound is armed, which the wait for room
// would outlast. Only a runner not yet being ended is tainted.
func (s *poolState) taint(r *pooled, graceMs int64) {
	if ending(r) {
		return
	}
	if !r.placed {
		r.h.Release(0)
	} else {
		r.h.Release(graceMs)
		s.armRetire(r, graceMs)
	}
	r.state, r.keptAt = tainted, time.Time{}
	s.refillLater(refillBackoff)
}

// retireResting releases r, which holds no work, at once, and holds it until
// the keeper retires it.
func (s *poolState) retireResting(r *pooled) {
	r.h.Release(0)
	r.state, r.keptAt = retiring, time.Time{}
	s.armRetire(r, 0)
}

// armRetire arms the deadline of r's release: its grace, then the
// retirement bound. A runner's one release arms it once: only a runner not
// yet being ended is tainted or released at rest.
func (s *poolState) armRetire(r *pooled, graceMs int64) {
	s.after(time.Duration(graceMs)*time.Millisecond+s.o.retireBound, poolTimer{kind: retireDue, runner: r.id})
}

// retire ends every runner of t's home. One whose spawn a take of the
// home's waits on is nobody's still, and stays; one being ended already is
// waited for too.
func (s *poolState) retire(t *retiral) {
	for _, r := range slices.Clone(s.runners) {
		if w := r.waiter; w != nil && isOf(t.home, w.take.Athanor) {
			s.withdraw(w.take.ExecutionID)
		}
	}
	for _, r := range s.runners {
		if !isOf(t.home, r.athanor) {
			continue
		}
		t.left[r] = true
		if r.state == idle {
			s.retireResting(r)
		} else {
			s.taint(r, 0)
		}
	}
	if len(t.left) == 0 {
		close(t.done)
		return
	}
	s.retirals = append(s.retirals, t)
}

// left is r gone from the pool: a retiral it was the last of is done.
func (s *poolState) left(r *pooled) {
	s.retirals = slices.DeleteFunc(s.retirals, func(t *retiral) bool {
		delete(t.left, r)
		if len(t.left) > 0 {
			return false
		}
		close(t.done)
		return true
	})
}

func (s *poolState) onTimer(t poolTimer) {
	switch t.kind {
	case refillDue:
		if t.seq == s.refillAt {
			s.refillAt = 0
			s.refill()
		}
		return
	}
	r := s.find(t.runner)
	if r == nil {
		return
	}
	switch t.kind {
	case idleDue:
		// An idle runner's time is read on the pool's clock: a timer of an
		// earlier keeping ends nothing.
		if r.state == idle && s.o.clock().Sub(r.keptAt) >= s.o.IdleTTL {
			s.retireResting(r)
			s.refill()
		}
	case retireDue:
		// Said so once and held: only the keeper's release gives back what
		// it holds.
		if r.state == tainted || r.state == retiring {
			s.o.Log.Error("runner %s was not retired by its keeper within the retirement bound; held until it is", r.id)
			s.told(r, PoolEvent{Kind: PoolGone, Gone: Gone{Kind: GoneUnretired}})
		}
	case takeDue:
		// A take whose deadline passed first: the runner stays the pool's,
		// spawned ahead, or being ended as it was.
		if r.waiter != nil && r.waiter.seq == t.seq {
			s.answerWaiter(r, ErrPastDeadline)
		}
	}
}

// refillLater refills after d, unless a refill is already due.
func (s *poolState) refillLater(d time.Duration) {
	if s.refillAt != 0 {
		return
	}
	s.refillAt = s.next()
	s.after(d, poolTimer{kind: refillDue, seq: s.refillAt})
}

// ---------------------------------------------------------------------------
// Taking and spawning
// ---------------------------------------------------------------------------

// takeFor gives t, from its ask or again once the uid it waited for is free,
// an idle runner of its athanor or a fresh one; otherwise a spawn, on a uid
// free, or once one is: it waits for the uid of a runner already being ended,
// or of the oldest kept runner, which gives way for it. With every uid held it
// waits on a runner spawned ahead that no take waits on, or with none is
// answered at once for want of a uid.
func (s *poolState) takeFor(t Take) {
	if t.Athanor == "" {
		// Reuse is keyed on the athanor: an empty one would be one key for
		// every caller that names none.
		s.tell(PoolEvent{Kind: PoolTaken, Label: t.Label, Err: ErrNoAthanor})
		return
	}
	if r := s.pick(t.Athanor); r != nil {
		r.state, r.athanor, r.execution, r.keptAt = busy, t.Athanor, t.ExecutionID, time.Time{}
		s.tell(PoolEvent{Kind: PoolTaken, Label: t.Label, Runner: r.h})
		s.refill()
		return
	}
	if r := s.uidFrom(); r != nil {
		r.waiter = s.waiter(t, r)
		return
	}
	if len(s.runners) >= s.uids {
		// One spawned ahead and unclaimed is spawning only while the keeper
		// refuses runners: pick gives it out otherwise.
		for _, r := range s.runners {
			if r.state == spawning && r.waiter == nil {
				r.waiter = s.waiter(t, r)
				return
			}
		}
		s.tell(PoolEvent{Kind: PoolTaken, Label: t.Label,
			Err: &KeeperRefused{Refusal: workerapi.KeeperRefusal(protocol.CodeCapacity, nil)}})
		return
	}
	r := s.spawn()
	if s.refusal != nil {
		// Answered once its own spawn is.
		r.waiter = s.waiter(t, r)
	} else {
		r.state, r.athanor, r.execution = busy, t.Athanor, t.ExecutionID
		s.tell(PoolEvent{Kind: PoolTaken, Label: t.Label, Runner: r.h})
	}
	s.refill()
}

// pick is an idle runner of athanor, then a fresh one, attached or still
// spawning (its assign waits for the attach), unless the keeper refuses
// runners and the one spawning is likely refused too.
func (s *poolState) pick(athanor string) *pooled {
	for _, r := range s.runners {
		if r.state == idle && r.athanor == athanor {
			return r
		}
	}
	for _, r := range s.runners {
		if r.state == fresh {
			return r
		}
	}
	if s.refusal == nil {
		for _, r := range s.runners {
			if r.state == spawning && r.waiter == nil {
				return r
			}
		}
	}
	return nil
}

// uidFrom is the runner whose uid a spawn waits for, every uid being held: one
// being ended that no take waits on yet, or the oldest kept runner, released
// for it; or nil, a uid being free or every one held by a runner at work.
func (s *poolState) uidFrom() *pooled {
	if len(s.runners) < s.uids {
		return nil
	}
	for _, r := range s.runners {
		if ending(r) && r.waiter == nil {
			return r
		}
	}
	if r := s.oldestKept(); r != nil {
		s.retireResting(r)
		return r
	}
	return nil
}

func (s *poolState) oldestKept() *pooled {
	var oldest *pooled
	for _, r := range s.runners {
		if r.state == idle && (oldest == nil || r.keptAt.Before(oldest.keptAt)) {
			oldest = r
		}
	}
	return oldest
}

// waiter is t's wait on r, by its own deadline.
func (s *poolState) waiter(t Take, r *pooled) *waiter {
	seq := s.next()
	return &waiter{take: t, seq: seq, timer: s.after(time.Until(t.Deadline), poolTimer{kind: takeDue, runner: r.id, seq: seq})}
}

// resume takes again a take that waited for the uid of r, now gone.
func (s *poolState) resume(r *pooled) {
	if w := r.waiter; w != nil {
		w.timer.Stop()
		r.waiter = nil
		s.takeFor(w.take)
	}
}

func (s *poolState) withdraw(executionID string) {
	for _, r := range s.runners {
		if r.waiter != nil && r.waiter.take.ExecutionID == executionID {
			s.answerWaiter(r, ErrWithdrawn)
			if r.state == spawning && !r.placed {
				s.taint(r, 0)
			}
			return
		}
	}
}

// refill keeps the warm floor's fresh runners, one runner while the keeper
// refuses runners, spawned when its wait is over. A runner refused once made
// holds its uid and place at the keeper until its release, so it counts among
// the runners ahead. It spawns only on a free uid: no kept runner gives way
// for the floor, which stands again when a uid frees.
func (s *poolState) refill() {
	if s.refusal != nil && s.refillAt != 0 {
		return
	}
	ahead := 0
	for _, r := range s.runners {
		if r.state == fresh || r.state == spawning || r.state == refused {
			ahead++
		}
	}
	target := admission.FloorRunners
	if s.refusal != nil {
		target = 1
	}
	wanted := max(target-ahead, 0)
	free := max(s.uids-len(s.runners), 0)
	for range min(wanted, free) {
		s.spawn()
	}
}

// spawn starts a runner's handle, which places and spawns it.
func (s *poolState) spawn() *pooled {
	o := HandleOptions{
		ID: newRunnerID(), ServiceID: s.o.ServiceID, Boot: s.o.Boot, Keeper: s.o.Keeper,
		Command: s.o.Command, Owner: s.put, Events: s.o.Events, Shared: s.o.Shared,
		WatchdogGrace: s.o.WatchdogGrace, Log: s.o.Log,
	}
	if s.o.handle != nil {
		s.o.handle(&o)
	}
	r := &pooled{h: StartHandle(o), id: o.ID, state: spawning}
	s.runners = append(s.runners, r)
	return r
}

// newRunnerID is a runner's id, as Prima.UUID7.generate_id("runner") makes
// one: "runner_" and a UUID of version 7, its first 48 bits the Unix
// milliseconds and the rest random.
func newRunnerID() string { return newID("runner") }

// newID is a fresh id of prefix: the prefix, an underscore and a UUID
// version 7 (Prima.UUID7.generate_id/1).
func newID(prefix string) string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	var ms [8]byte
	binary.BigEndian.PutUint64(ms[:], uint64(time.Now().UnixMilli()))
	copy(b[:6], ms[2:])
	b[6] = b[6]&0x0f | 0x70
	b[8] = b[8]&0x3f | 0x80
	h := hex.EncodeToString(b[:])
	return prefix + "_" + h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
}
