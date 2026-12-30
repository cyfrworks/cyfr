// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The service's own figures, which no wire carries.
const (
	// claimWindow is the furthest off a start's deadline is, whatever its
	// assignment's claim_by (Prima.Assignment.claim_window_ms/0).
	claimWindow = 30 * time.Second
	// startAnswerRoom is how long past the claim window a start's caller
	// waits for the service's answer: a handle answers an assign by the
	// deadline, or half a second past it is failed (assignAnswer).
	startAnswerRoom = time.Second
	// callWait is how long a kill's or a status's caller waits for the
	// service.
	callWait = 5 * time.Second
	// remembered is how many ended executions of a home the service
	// remembers.
	remembered = 10_000
)

// ServiceOptions are what the runtime service starts with.
type ServiceOptions struct {
	// ServiceID is the service's own id, and Boot this boot's: every
	// assignment it takes names both.
	ServiceID, Boot string
	// Keeper runs its runners, each the program Command names
	// (RunnerCommand when empty).
	Keeper  Keeper
	Command []string
	// IdleTTL is how long a runner is kept idle for its athanor,
	// WatchdogGrace how far past a subtree's deadline a runner may hold it,
	// and ReleaseGraceMs a killed runner's grace to report.
	IdleTTL        time.Duration
	WatchdogGrace  time.Duration
	ReleaseGraceMs int64
	// Log is the service's log.
	Log Logger

	// The tests' own: what shapes the pool's options and the homes, and the
	// forwarder's wait (flushWait when 0).
	pool        func(*PoolOptions)
	homes       func(*Homes)
	forwardWait time.Duration
}

// Service is the worker service: it takes each assignment a home dispatches,
// hands it to a runner of its pool, kills runners, and reports each runner
// that ends holding attempts open. Homes (homes.go) is how a home reaches it.
//
// What it holds is each home's own: a home is told and given nothing of
// another's, whatever ids it names. Whose a question is is the opening its
// stream is of, which its hello proved, and never what the question says.
//
// One goroutine holds its state and is the pool's one owner: it reads,
// from one mailbox and in order, what the homes ask (a start, a kill, the
// attempts it holds) and an opening's end, every event of the pool's (each
// take's answer and what each runner it was given does), each assign's
// outcome and each report's end, and it never waits on anything: a start's
// take is asked of the pool without waiting, its assign runs on a
// goroutine of its own (Handle.Assign waits for the runner), and each
// report on one of its own, which never holds the service up.
//
// A start has one deadline, its assignment's claim_by read once as the
// start is read and never further off than claimWindow: its take, its
// assign and the one more each end by then, and once it has passed no
// runner is taken and nothing of its work is sent. A start none of which
// reached its runner (Unsent) is sent once more, to another; one whose
// write may have arrived, whose handle did not answer, or that was refused
// any other way taints its runner and answers unavailable, never sent
// again. A runner the keeper refused for its start answers that refusal: no
// room (no_memory) with what holds the memory, any other with its
// sentence. What the pool tells of a runner whose assign is in flight, a
// take's answer handing it out again among it, is read once the assign is
// answered, in the order it came, as if the assign had answered first.
//
// A runner tells the service each child it starts, so the service knows
// which runner holds which child. A kill of a subtree's root taints its
// runner with the release grace; of a child a runner said it holds, that
// runner is sent a cancel_child; of a start under way, its take is
// withdrawn or its runner tainted, and the start answers unavailable once
// its take or its assign returns. A kill of an execution a runner of this
// boot held is ok again; of one no runner holds or held it is not_found,
// offered all the same to every busy runner while one is.
//
// A runner that ends holding its subtree (its exit, its end without one,
// its unclean completion, or a completion naming another execution than
// its root) is reported once to the opening that assigned it, naming the runner the service assigned, every attempt it held (the root,
// then each child it said it started), then what its exit lists that the
// service does not hold, cut at what one report can name
// (workerwire.MaxReportAttempts); a child that would take what the service
// holds past that bound ends the runner as a kill of its root does. A
// report runs on a goroutine of its own, bounded by its calls' windows, and
// ends with its opening.
//
// An opening that ends takes everything it runs with it (EndOpening): its
// starts are answered unavailable, its runners end with no grace, at work or
// at rest, and nobody is told, since whoever would be has gone.
type Service struct {
	o    ServiceOptions
	box  *mailbox[serviceMsg]
	pool *Pool
	ctx  context.Context
	// shared is what it has a part in with its runners' relays: what a home asks has the
	// room that its runs' requests have.
	shared *Shared
}

type serviceMsg struct {
	start    *start
	gives    *givenUp
	kill     *killAsk
	attempts *attemptsAsk
	ends     *endAsk
	retired  *endAsk
	pool     *PoolEvent
	assigned *assignDone
	reported bool
	await    chan struct{}
}

// named is something of one home's, by the id the home gave it.
type named struct{ home, id string }

// killAsk is an order of the opening's own: what it finds by the time it is
// read is another opening's where its own has ended.
type killAsk struct {
	opening *Opening
	id      string
	reply   chan bool
}

type attemptsAsk struct {
	opening *Opening
	reply   chan []string
}

// endAsk is an opening's end; done closes once nothing it ran is left, its
// runners in the pool first (retired).
type endAsk struct {
	opening *Opening
	retired bool
	done    chan struct{}
}

type assignDone struct {
	runner *Handle
	err    error
}

// startOutcome is how a start was answered.
type startOutcome int

const (
	startOK startOutcome = iota + 1
	// startMalformed: the start is not one this service takes.
	startMalformed
	// startUnavailable: no runner ran it, the keeper's refusal of its
	// runner beside it where it refused one (no_memory with its held).
	startUnavailable
)

type startAnswer struct {
	outcome startOutcome
	refusal *workerapi.Refusal
}

// what is the start's execution.
func (s *start) what() named { return named{s.work.Opening.Home, s.work.Assignment.ExecutionID} }

// start is one start the service is serving, which has one of its opening's
// places for starts until it is answered.
type start struct {
	work   Work
	reply  chan startAnswer
	resend bool
	label  int
	// given says that it was given a runner, or, false, that it waits for another; and done
	// closes once it is answered.
	given chan bool
	done  chan struct{}
	// gave is why it gave its place up before it had a runner, nil for one that did not.
	gave *workerapi.Refusal
}

func (s *start) answer(a startAnswer) {
	s.reply <- a
	close(s.done)
	<-s.work.Opening.starts
}

// assigning is a start's assign in flight to its runner, with what the
// pool told of that runner meanwhile.
type assigning struct {
	start    *start
	buffered []PoolEvent
}

// holding is the subtree a runner holds: its root, the opening that started
// it, which its report goes to, the children the runner said it started, in order,
// with their attempts, and whether a child went past the report's bound.
type holding struct {
	runner    *Handle
	execution string
	attempt   string
	opening   *Opening
	children  map[string]string
	order     []string
	overBound bool
}

type serviceState struct {
	s         *Service
	held      map[*Handle]*holding
	roots     map[named]*Handle
	starting  map[named]*start
	takes     map[int]*start
	assigning map[*Handle]*assigning
	refusing  map[*Handle]*start
	killed    map[named]bool
	ended     map[string]*memory // by home
	ending    []*endAsk
	labels    int
	reports   int
	awaiting  []chan struct{}
}

// StartService starts the runtime service: its pool (which asks the keeper
// for its uids and spawns the warm floor's runners) and its own goroutine,
// each ending with ctx, which lasts as long as the role. A pool that cannot
// start starts no service.
func StartService(ctx context.Context, o ServiceOptions) (*Service, error) {
	s := &Service{o: o, box: newMailbox[serviceMsg](), ctx: ctx, shared: NewShared()}
	po := PoolOptions{
		ServiceID: o.ServiceID, Boot: o.Boot, Keeper: o.Keeper, Command: o.Command,
		Owner:         func(e PoolEvent) { s.box.Put(serviceMsg{pool: &e}) },
		Events:        (*Opening).forward,
		WatchdogGrace: o.WatchdogGrace, IdleTTL: o.IdleTTL, Log: o.Log, Shared: s.shared,
	}
	if o.pool != nil {
		o.pool(&po)
	}
	pool, err := StartPool(ctx, po)
	if err != nil {
		return nil, err
	}
	s.pool = pool
	st := &serviceState{
		s: s, held: map[*Handle]*holding{}, roots: map[named]*Handle{}, starting: map[named]*start{},
		takes: map[int]*start{}, assigning: map[*Handle]*assigning{}, refusing: map[*Handle]*start{}, killed: map[named]bool{},
		ended: map[string]*memory{},
	}
	go st.run()
	return s, nil
}

// NewBoot is a fresh boot id, which a service welcomes every home with and
// which every assignment it takes names.
func NewBoot() string { return newID("boot") }

// begins starts what an opening has of the service's own: the forwarder of
// its runners' events, which ends with it.
func (s *Service) begins(o *Opening) {
	wait := s.o.forwardWait
	if wait == 0 {
		wait = flushWait
	}
	o.events = startForwarder(o.ctx, func(ctx context.Context, events []runnerwire.Event) (reported, string) {
		return o.reportEvents(ctx, events, s.o.Log)
	}, wait, s.o.Log)
}

// Pool is the service's pool.
func (s *Service) Pool() *Pool { return s.pool }

func (st *serviceState) run() {
	for {
		select {
		case <-st.s.box.C():
			for _, m := range st.s.box.Take() {
				st.handle(m)
			}
		case <-st.s.ctx.Done():
			return
		}
	}
}

func (st *serviceState) handle(m serviceMsg) {
	switch {
	case m.start != nil:
		st.onStart(m.start)
	case m.gives != nil:
		st.onGives(m.gives)
	case m.kill != nil:
		m.kill.reply <- st.onKill(m.kill.opening, m.kill.id)
		<-m.kill.opening.orders
	case m.attempts != nil:
		m.attempts.reply <- st.attemptsHeld(m.attempts.opening)
		<-m.attempts.opening.orders
	case m.ends != nil:
		st.onEnd(m.ends)
	case m.retired != nil:
		m.retired.retired = true
		st.answerEnded()
	case m.pool != nil:
		st.onPool(*m.pool)
	case m.assigned != nil:
		st.onAssigned(*m.assigned)
	case m.reported:
		st.reports--
		st.answerAwaiting()
	case m.await != nil:
		st.awaiting = append(st.awaiting, m.await)
		st.answerAwaiting()
	}
}

// ---------------------------------------------------------------------------
// What a home asks
// ---------------------------------------------------------------------------

// checkStart reads the assignment, input and sealed keys of a start o asks
// for as the service takes them, or false: the assignment read, naming this
// service and boot and given out by o, every id in it o's home's own
// (boundOf), its input the one its digest names and a JSON object, and its
// keys opened under o's seal key as the attempt it names on this service. It
// holds no state, and runs on its caller's goroutine.
func (s *Service) checkStart(o *Opening, token, input, sealed string, now time.Time) (Work, bool) {
	a, err := assignment.Read(token)
	if err != nil || a.Service != s.o.ServiceID || a.Boot != s.o.Boot {
		return Work{}, false
	}
	sum := sha256.Sum256([]byte(input))
	if a.InputDigest != "sha256:"+hex.EncodeToString(sum[:]) {
		return Work{}, false
	}
	keys, err := workerauth.OpenAttemptKeys(o.seal, sealed)
	if err != nil {
		return Work{}, false
	}
	if _, names := boundOf(a, keys, o); !names {
		return Work{}, false
	}
	// The runner reads it: what a guest is given may hold many times its length.
	document := []byte(input)
	object, _ := wirejson.Outline(document, 0, 1, wirejson.MaxValues)
	if text, _ := object.(wirejson.Unread); len(text) == 0 || text[0] != '{' {
		return Work{}, false
	}
	return Work{Assignment: a, Input: document, Keys: keys, Opening: o, Deadline: deadline(a, now)}, true
}

// deadline is a start's one deadline: its assignment's claim_by, never
// further off than claimWindow, on the monotonic clock.
func deadline(a assignment.Assignment, now time.Time) time.Time {
	nowMs := uint64(max(now.UnixMilli(), 0))
	switch {
	case a.ClaimBy <= nowMs:
		return now
	case a.ClaimBy-nowMs >= uint64(claimWindow.Milliseconds()):
		return now.Add(claimWindow)
	}
	return now.Add(time.Duration(a.ClaimBy-nowMs) * time.Millisecond)
}

// Start serves a checked start, and answers how; its caller waits past
// the start's deadline for that answer, so nothing is sent after it was
// answered. ctx is whoever waits for it, and no more: a start that was begun
// goes on without them. One past as many as an opening may have under way
// waits for one of them to be answered first.
func (s *Service) Start(ctx context.Context, w Work, room *request) startAnswer {
	unavailable := startAnswer{outcome: startUnavailable}
	timer := time.NewTimer(claimWindow + startAnswerRoom)
	defer timer.Stop()
	select {
	case w.Opening.starts <- struct{}{}:
	case <-timer.C:
		room.gone()
		return startAnswer{outcome: startUnavailable, refusal: &noRoom}
	case <-ctx.Done():
		room.gone()
		return unavailable
	}
	reply := make(chan startAnswer, 1)
	it := &start{work: w, reply: reply, resend: true, given: make(chan bool, 4), done: make(chan struct{})}
	go s.houses(it, room)
	s.box.Put(serviceMsg{start: it})
	select {
	case a := <-reply:
		return a
	case <-timer.C:
	case <-ctx.Done():
	case <-s.ctx.Done():
	}
	return unavailable
}

// errServiceBusy is a caller the service did not answer within callWait.
var errServiceBusy = errors.New("runtime: the service did not answer")

// Kill ends what holds o's executionID, and answers whether a runner of this
// boot holds or held it for o. ctx is whoever waits for it.
func (s *Service) Kill(ctx context.Context, o *Opening, executionID string) (bool, error) {
	reply := make(chan bool, 1)
	return ordered(ctx, s, o, serviceMsg{kill: &killAsk{opening: o, id: executionID, reply: reply}}, reply)
}

// Attempts are every attempt a runner of this boot holds for o: each
// subtree's root and the children its runner said it started. ctx is whoever
// waits for them.
func (s *Service) Attempts(ctx context.Context, o *Opening) ([]string, error) {
	reply := make(chan []string, 1)
	return ordered(ctx, s, o, serviceMsg{attempts: &attemptsAsk{opening: o, reply: reply}}, reply)
}

// ordered puts one of o's orders to the service, and answers its reply within
// callWait and ctx. An order has one of o's places until the service read it,
// whoever still waits for it, so that no more of a home's are ever in its
// mailbox.
func ordered[T any](ctx context.Context, s *Service, o *Opening, m serviceMsg, reply <-chan T) (T, error) {
	timer := time.NewTimer(callWait)
	defer timer.Stop()
	var zero T
	select {
	case o.orders <- struct{}{}:
	case <-timer.C:
		return zero, errServiceBusy
	case <-ctx.Done():
		return zero, ctx.Err()
	}
	s.box.Put(m)
	select {
	case v := <-reply:
		return v, nil
	case <-timer.C:
		return zero, errServiceBusy
	case <-ctx.Done():
		return zero, ctx.Err()
	case <-s.ctx.Done():
		return zero, s.ctx.Err()
	}
}

// EndOpening ends everything o runs here with no grace, once o has ended,
// and closes what it answers when nothing of it is left.
func (s *Service) EndOpening(o *Opening) <-chan struct{} {
	done := make(chan struct{})
	s.box.Put(serviceMsg{ends: &endAsk{opening: o, done: done}})
	return done
}

// AwaitReports answers once no report of a runner's end is in flight:
// each answered by CYFR, or given up; or ctx's error.
func (s *Service) AwaitReports(ctx context.Context) error {
	done := make(chan struct{})
	s.box.Put(serviceMsg{await: done})
	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-s.ctx.Done():
		return s.ctx.Err()
	}
}

// Status is the service's status as o's home has it: its pool's runners
// counted, those of the home and the fresh ones, the memory bound its keeper
// holds each to and the keeper's refusal, beside its service, boot and every
// attempt it holds for o. ctx is whoever waits for it.
func (s *Service) Status(ctx context.Context, o *Opening) (workerapi.Status, error) {
	attempts, err := s.Attempts(ctx, o)
	if err != nil {
		return workerapi.Status{}, err
	}
	p := s.pool.Status(o.Home)
	return workerapi.Status{
		Service: s.o.ServiceID, Boot: s.o.Boot, Runners: p.Runners, Attempts: attempts,
		MemoryBytes: p.MemoryBytes, Refusal: p.Refusal,
	}, nil
}

// ---------------------------------------------------------------------------
// Starting
// ---------------------------------------------------------------------------

func (st *serviceState) onStart(s *start) {
	what := s.what()
	switch {
	case s.work.Opening.Ended():
		// Its opening's end was read before it, or is about to be: nothing
		// of the opening's is begun.
		s.answer(startAnswer{outcome: startUnavailable})
		return
	case st.roots[what] != nil || st.starting[what] != nil:
		s.answer(startAnswer{outcome: startMalformed})
		return
	}
	st.starting[what] = s
	st.take(s)
}

// take asks the pool for a runner for s while its deadline has not passed.
func (st *serviceState) take(s *start) {
	a := s.work.Assignment
	if !time.Now().Before(s.work.Deadline) {
		st.taken(s, PoolEvent{Kind: PoolTaken, Err: ErrPastDeadline})
		return
	}
	st.labels++
	s.label = st.labels
	st.takes[s.label] = s
	st.s.pool.Take(Take{Athanor: a.AthanorID, ExecutionID: a.ExecutionID, Deadline: s.work.Deadline, Label: s.label})
}

// taken is the pool's answer to s's take: its runner is assigned, or s is
// answered; a start a kill reached meanwhile is answered unavailable, the
// runner it was given tainted under its execution.
func (st *serviceState) taken(s *start, e PoolEvent) {
	execution := s.work.Assignment.ExecutionID
	var refused *KeeperRefused
	switch {
	case st.killed[s.what()]:
		if e.Runner != nil {
			st.s.pool.Taint(e.Runner.ID(), 0, execution)
		}
		st.answer(s, startAnswer{outcome: startUnavailable, refusal: s.gave})
	case e.Err == nil:
		st.assigning[e.Runner] = &assigning{start: s}
		s.given <- true
		runner, w := e.Runner, s.work
		go func() {
			err := runner.Assign(w)
			st.s.box.Put(serviceMsg{assigned: &assignDone{runner: runner, err: err}})
		}()
	case errors.As(e.Err, &refused):
		refusal := refused.Refusal
		st.answer(s, startAnswer{outcome: startUnavailable, refusal: &refusal})
	default:
		st.s.o.Log.Error("no runner for %s: %v", execution, e.Err)
		st.answer(s, startAnswer{outcome: startUnavailable})
	}
}

// houses has what it holds charged until it is answered, whoever still waits for that: in
// the room it came in, for as long as a runner is commonly waited for; then, while it waits
// for one, among the starts that do, and it gives way as those do; and once it has one, of
// what that runner may hold, which has no call and no fetch open before its work.
func (s *Service) houses(it *start, room *request) {
	var place *place
	defer func() { room.gone(); place.gone() }()
	settles := time.NewTimer(startSettles)
	defer settles.Stop()
	gives := func(why *workerapi.Refusal) { s.box.Put(serviceMsg{gives: &givenUp{start: it, why: why}}) }
	for {
		select {
		case <-it.done:
			return
		case <-s.ctx.Done():
			return
		case given := <-it.given:
			room.gone()
			place.gone()
			if settles.Stop(); !given {
				settles.Reset(0)
			}
		case <-settles.C:
			holds := int64(len(it.work.Assignment.Token)+len(it.work.Input)) + startHolds
			if place = s.shared.starts.take(it.work.Opening.Home, holds, func() { gives(&gaveWay) }); place == nil {
				gives(&noRoom)
			}
			room.gone()
		}
	}
}

// givenUp is a start that gives its place up, and why.
type givenUp struct {
	start *start
	why   *workerapi.Refusal
}

// onGives has a start that waits for a runner still give its place up: it is answered
// unavailable, and nothing of it ran.
func (st *serviceState) onGives(g *givenUp) {
	s := g.start
	if what := s.what(); st.starting[what] == s && st.assignedRunner(s) == nil {
		st.s.pool.Withdraw(what.id)
		st.killed[what], s.gave = true, g.why
	}
}

// onAssigned is an assign's outcome, then what the pool told of its runner
// meanwhile, in the order it came. An assign that reached its runner after
// a kill was read is held as any is, before the start answers unavailable:
// the runner, tainted, may have started children, and its end is reported.
func (st *serviceState) onAssigned(d assignDone) {
	a := st.assigning[d.runner]
	delete(st.assigning, d.runner)
	s := a.start
	execution := s.work.Assignment.ExecutionID
	var unsent *Unsent
	switch {
	case st.killed[s.what()]:
		if d.err == nil {
			st.hold(d.runner, s)
		}
		st.s.pool.Taint(d.runner.ID(), 0, execution)
		st.answer(s, startAnswer{outcome: startUnavailable})
	case d.err == nil:
		st.hold(d.runner, s)
		st.answer(s, startAnswer{outcome: startOK})
	case errors.As(d.err, &unsent) && strings.HasPrefix(unsent.Reason, refusedPlace):
		// The keeper refused the runner's place, for room or another
		// reason: no runner of it ran, and another would wait as it did. The
		// start answers the keeper's refusal, which the pool tells, with what
		// holds the memory, as that runner's end: among what the pool told
		// meanwhile, read below, or still to come.
		st.refusing[d.runner] = s
	case errors.As(d.err, &unsent) && s.resend:
		st.s.o.Log.Warn("the assign of %s reached nothing of runner %s (%s) and is sent to another", execution, d.runner.ID(), unsent.Reason)
		st.s.pool.Taint(d.runner.ID(), 0, execution)
		s.resend = false
		s.given <- false
		st.take(s)
	default:
		st.s.o.Log.Error("the assign of %s was not sent: %v", execution, d.err)
		st.s.pool.Taint(d.runner.ID(), 0, execution)
		st.answer(s, startAnswer{outcome: startUnavailable})
	}
	for _, e := range a.buffered {
		st.onPool(e)
	}
}

// refusedPlace begins the reason of an assign whose runner's place the
// keeper refused (Handle.Assign).
const refusedPlace = "refused: "

// answerRefused answers a start whose runner's place the keeper refused
// with that refusal, and unavailable for any other end.
func (st *serviceState) answerRefused(s *start, g Gone) {
	if g.Kind == GoneRefused && g.Refusal != nil && !st.killed[s.what()] {
		refusal := *g.Refusal
		st.answer(s, startAnswer{outcome: startUnavailable, refusal: &refusal})
		return
	}
	st.answer(s, startAnswer{outcome: startUnavailable})
}

func (st *serviceState) answer(s *start, a startAnswer) {
	delete(st.starting, s.what())
	delete(st.killed, s.what())
	s.answer(a)
	st.answerEnded()
}

// hold makes s's work the subtree runner holds, until its end.
func (st *serviceState) hold(runner *Handle, s *start) {
	a := s.work.Assignment
	st.held[runner] = &holding{
		runner: runner, execution: a.ExecutionID, attempt: a.Attempt,
		opening: s.work.Opening, children: map[string]string{},
	}
	st.roots[s.what()] = runner
}

// ---------------------------------------------------------------------------
// What the pool tells
// ---------------------------------------------------------------------------

// onPool is one of the pool's events. One naming a runner whose assign is
// in flight waits for the assign's outcome.
func (st *serviceState) onPool(e PoolEvent) {
	if e.Runner != nil {
		if a := st.assigning[e.Runner]; a != nil {
			a.buffered = append(a.buffered, e)
			return
		}
	}
	if e.Kind == PoolTaken {
		label, _ := e.Label.(int)
		s := st.takes[label]
		if s == nil {
			return
		}
		delete(st.takes, label)
		st.taken(s, e)
		return
	}
	if s := st.refusing[e.Runner]; s != nil && e.Kind == PoolGone {
		delete(st.refusing, e.Runner)
		st.answerRefused(s, e.Gone)
		return
	}
	h := st.held[e.Runner]
	if h == nil {
		return
	}
	switch e.Kind {
	case PoolComplete:
		// The pool tells one end of a subtree, its first, and takes the
		// runner back at it: a complete is that end whatever execution the
		// runner names in it. An unclean one may leave attempts open at CYFR
		// (a child the service cancelled, a close CYFR answered ended), and
		// one naming another execution than its root leaves CYFR no word of
		// the subtree's: each is reported, as an exit is.
		c := e.Message.(runnerwire.Complete)
		if c.ExecutionID != h.execution || !c.Clean {
			st.report(h, nil, "", nil)
		}
		st.forget(h)
	case PoolExit:
		st.report(h, e.Message.(runnerwire.Exit).Open, "", nil)
		st.forget(h)
	case PoolChild:
		c := e.Message.(runnerwire.Child)
		st.child(h, c.ExecutionID, c.Attempt)
	case PoolGone:
		refusal := ""
		if e.Gone.Kind == GoneRefused && e.Gone.Refusal != nil {
			refusal = e.Gone.Refusal.Reason
		}
		var memory *string
		if e.Gone.Kind == GoneExited && e.Gone.Exit != nil {
			memory = e.Gone.Exit.Memory
		}
		st.report(h, nil, refusal, memory)
		st.forget(h)
	}
}

// child is a child the runner said it started: it joins what the service
// holds for it, unless it would take the root and every child past what
// one report can name. Then it is remembered as ended, and the runner is
// ended once, as a kill of its root ends it: its report names what the
// service held. A child its opening did not give out is nothing the service
// can hold for the runner, whose word it is: it is not held.
func (st *serviceState) child(h *holding, execution, attempt string) {
	_, known := h.children[execution]
	switch {
	case !h.opening.owns(execution) || !h.opening.owns(attempt):
		st.s.o.Log.Warn("runner %s (%s) named a child of another home, which is not held", h.runner.ID(), h.execution)
	case known || len(h.children)+2 <= workerwire.MaxReportAttempts:
		if !known {
			h.order = append(h.order, execution)
		}
		h.children[execution] = attempt
	case h.overBound:
		st.remember(h, execution)
	default:
		st.s.pool.Taint(h.runner.ID(), st.s.o.ReleaseGraceMs, h.execution)
		st.s.o.Log.Warn("runner %s (%s) started a child past the %d attempts one report can name, and is ended",
			h.runner.ID(), h.execution, workerwire.MaxReportAttempts)
		h.overBound = true
		st.remember(h, execution)
	}
}

// forget ends h: its root and children are ended for this boot, so a kill
// of any of them is ok from now on.
func (st *serviceState) forget(h *holding) {
	delete(st.held, h.runner)
	if root := (named{h.opening.Home, h.execution}); st.roots[root] == h.runner {
		delete(st.roots, root)
	}
	st.remember(h, h.execution)
	for _, c := range h.order {
		st.remember(h, c)
	}
}

// remember writes down that an execution h's runner held has ended, for its
// opening alone.
func (st *serviceState) remember(h *holding, execution string) {
	if h.opening.Ended() {
		return
	}
	of := st.ended[h.opening.Home]
	if of == nil {
		of = newMemory(remembered)
		st.ended[h.opening.Home] = of
	}
	of.remember(execution)
}

// ---------------------------------------------------------------------------
// Killing
// ---------------------------------------------------------------------------

// onKill is o's kill of execution. An opening that has ended runs nothing: what
// is its home's by the time its order is read is a later opening's.
func (st *serviceState) onKill(o *Opening, execution string) bool {
	if o.Ended() {
		return false
	}
	what := named{o.Home, execution}
	if runner := st.roots[what]; runner != nil {
		st.s.pool.Taint(runner.ID(), st.s.o.ReleaseGraceMs, execution)
		return true
	}
	for _, h := range st.held {
		if h.opening != o {
			continue
		}
		if _, holds := h.children[execution]; holds {
			st.s.pool.CancelChildOf(h.runner.ID(), execution)
			return true
		}
	}
	if s := st.starting[what]; s != nil {
		// A runner it is being assigned is tainted now, and a take waiting
		// inside the pool on its runner's spawn withdrawn, either of which
		// ends a runner still waiting for its place, so that place does not
		// hold its turn in the keeper's queue for a start already dead.
		if runner := st.assignedRunner(s); runner != nil {
			st.s.pool.Taint(runner.ID(), st.s.o.ReleaseGraceMs, execution)
		} else {
			st.s.pool.Withdraw(execution)
		}
		st.killed[what] = true
		return true
	}
	if of := st.ended[o.Home]; of != nil && of.has(execution) {
		return true
	}
	// A child a runner started so recently that its word has not arrived is
	// still reached: the kill found no runner holding it, so its cancel is
	// offered to every busy runner of the home's.
	st.s.pool.CancelChild(o.Home, execution)
	return false
}

// onEnd ends everything the opening e names runs. Its starts are killed, so
// that whatever comes of them is answered unavailable; its runners are the
// home's in the pool, which ends each; and what they held is forgotten
// untold. A home has one opening at a time, so what is its home's is its
// own.
func (st *serviceState) onEnd(e *endAsk) {
	o := e.opening
	for what, s := range st.starting {
		if s.work.Opening != o {
			continue
		}
		if st.assignedRunner(s) == nil {
			st.s.pool.Withdraw(what.id)
		}
		st.killed[what] = true
	}
	delete(st.ended, o.Home)
	st.ending = append(st.ending, e)
	gone := st.s.pool.Retire(o.Home)
	go func() {
		select {
		case <-gone:
			st.s.box.Put(serviceMsg{retired: e})
		case <-st.s.ctx.Done():
		}
	}()
}

// answerEnded answers each end of an opening whose runners are gone and
// whose every start was answered.
func (st *serviceState) answerEnded() {
	st.ending = slices.DeleteFunc(st.ending, func(e *endAsk) bool {
		if !e.retired {
			return false
		}
		for _, s := range st.starting {
			if s.work.Opening == e.opening {
				return false
			}
		}
		close(e.done)
		return true
	})
}

func (st *serviceState) assignedRunner(s *start) *Handle {
	for runner, a := range st.assigning {
		if a.start == s {
			return runner
		}
	}
	return nil
}

// attemptsHeld are every attempt a runner of this boot holds for o.
func (st *serviceState) attemptsHeld(o *Opening) []string {
	out := []string{}
	for _, h := range st.held {
		if h.opening == o {
			out = append(out, heldBy(h)...)
		}
	}
	return out
}

// heldBy is every attempt the service assigned one runner: its root and
// the children it said it started, each once.
func heldBy(h *holding) []string {
	out := []string{h.attempt}
	for _, c := range h.order {
		if a := h.children[c]; !slices.Contains(out, a) {
			out = append(out, a)
		}
	}
	return out
}

// ---------------------------------------------------------------------------
// Reports
// ---------------------------------------------------------------------------

// report reports the end of h's runner, whose exit listed open, with the
// code of the keeper's refusal of it or the memory limit that ended it, on
// a goroutine of its own beside the service, which never waits on CYFR:
// what the service held, then what open lists that it does not hold, cut
// at what one report can name. Nobody is told what an opening held that has
// ended.
func (st *serviceState) report(h *holding, open []string, refusal string, memory *string) {
	if h.opening.Ended() {
		return
	}
	attempts := heldBy(h)
	for _, a := range open {
		if h.opening.owns(a) && !slices.Contains(attempts, a) {
			attempts = append(attempts, a)
		}
	}
	leftOut := max(len(attempts)-workerwire.MaxReportAttempts, 0)
	attempts = attempts[:len(attempts)-leftOut]
	st.reports++
	s, runner, execution := st.s, h.runner.ID(), h.execution
	go func() {
		defer s.box.Put(serviceMsg{reported: true})
		if leftOut > 0 {
			s.o.Log.Warn("the exit of runner %s (%s) leaves %d attempts out of its report, past the %d one report can name; they lapse on their own leases",
				runner, execution, leftOut, workerwire.MaxReportAttempts)
		}
		outcome, why := h.opening.runnerExited(h.opening.ctx, runner, attempts, refusal, memory, s.o.Log)
		if outcome != reportedOK && !h.opening.Ended() {
			s.o.Log.Error("the exit of runner %s (%s) was not reported: %s", runner, execution, why)
		}
	}()
}

func (st *serviceState) answerAwaiting() {
	if st.reports > 0 {
		return
	}
	for _, done := range st.awaiting {
		close(done)
	}
	st.awaiting = nil
}

// ---------------------------------------------------------------------------
// What the service remembers
// ---------------------------------------------------------------------------

// memory is the last bound ids remembered, the oldest dropped first; an id
// remembered again keeps its place.
type memory struct {
	bound int
	ids   map[string]bool
	order []string
}

func newMemory(bound int) *memory { return &memory{bound: bound, ids: map[string]bool{}} }

func (m *memory) remember(id string) {
	if m.ids[id] {
		return
	}
	m.ids[id] = true
	m.order = append(m.order, id)
	if len(m.order) > m.bound {
		delete(m.ids, m.order[0])
		m.order = m.order[1:]
	}
}

func (m *memory) has(id string) bool { return m.ids[id] }
