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

// The service's own figures, which no wire carries; each is
// Locus.Runtime.WorkerService's until the swap removes it.
const (
	// claimWindow is the furthest off a start's deadline is, whatever its
	// assignment's claim_by (Prima.Assignment.claim_window_ms/0).
	claimWindow = 30 * time.Second
	// startAnswerRoom is how long past the claim window a start's caller
	// waits for the service's answer: a handle answers an assign by the
	// deadline, or half a second past it is failed (assignAnswer).
	startAnswerRoom = time.Second
	// callWait is how long a kill's or a status's caller waits for the
	// service, GenServer.call's default.
	callWait = 5 * time.Second
	// remembered is how many ended executions, and how many kills offered
	// to every busy runner, the service remembers.
	remembered = 10_000
)

// ServiceOptions are what the runtime service starts with.
type ServiceOptions struct {
	// Credentials are the service's own.
	Credentials Credentials
	// Boot is this boot's id, which every assignment it takes names.
	Boot string
	// Keeper runs its runners, each the program Command names
	// (RunnerCommand when empty).
	Keeper  Keeper
	Command []string
	// Host posts its runners' calls and its own reports; Count counts what
	// it holds for them.
	Host  *HostClient
	Count *Count
	// IdleTTL is how long a runner is kept idle for its athanor,
	// WatchdogGrace how far past a subtree's deadline a runner may hold it,
	// and ReleaseGraceMs a killed runner's grace to report.
	IdleTTL        time.Duration
	WatchdogGrace  time.Duration
	ReleaseGraceMs int64
	// Nonces are the listener's: the nonces it has seen within its header
	// window.
	Nonces Nonces
	// Log is the service's log.
	Log Logger

	// The tests' own: what shapes the pool's options, and the forwarder's
	// wait (flushWait when 0).
	pool        func(*PoolOptions)
	forwardWait time.Duration
}

// Nonces are a listener's nonces seen within its header window
// (role.Nonces): Fresh records a nonce and answers whether it is seen for
// the first time at now, in Unix milliseconds.
type Nonces interface {
	Fresh(nonce string, now int64) bool
}

// Service is the worker service (Locus.Runtime.WorkerService): it takes each
// assignment CYFR dispatches, hands it to a runner of its pool, kills
// runners, and reports each runner that ends holding attempts open. Its
// listener (Handler) is how CYFR reaches it.
//
// One goroutine holds its state and is the pool's one owner: it reads,
// from one mailbox and in order, what its listener's handlers ask (a
// start, a kill, the attempts it holds), every event of the pool's (each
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
// runner is sent a cancel_child, and its unclean completion is reported
// naming the child; of a start under way, its take is withdrawn or its
// runner tainted, and the start answers unavailable once its take or its
// assign returns. A kill of an execution a runner of this boot held is ok
// again; of one no runner holds or held it is not_found, offered all the
// same to every busy runner while one is, and remembered so that a runner
// assigned before it that then says it started that child holds it as one
// the service cancelled.
//
// A runner that ends holding its subtree (its exit, its end without one,
// or its unclean completion after a cancel of one of its children) is
// reported once to the member that assigned it, at that member's address,
// naming the runner the service assigned, every attempt it held (the root,
// then each child it said it started), then what its exit lists that the
// service does not hold, cut at what one report can name
// (workerwire.MaxReportAttempts); a child that would take what the service
// holds past that bound ends the runner as a kill of its root does. A
// report runs on a goroutine of its own, bounded by its calls' windows, and
// ends with the service.
type Service struct {
	o      ServiceOptions
	box    *mailbox[serviceMsg]
	pool   *Pool
	events *Forwarder
	ctx    context.Context
}

type serviceMsg struct {
	start    *start
	kill     *killAsk
	attempts chan []string
	pool     *PoolEvent
	assigned *assignDone
	reported bool
	await    chan struct{}
}

type killAsk struct {
	execution string
	reply     chan bool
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

// start is one start the service is serving.
type start struct {
	work   Work
	reply  chan startAnswer
	resend bool
	label  int
}

// assigning is a start's assign in flight to its runner, with what the
// pool told of that runner meanwhile.
type assigning struct {
	start    *start
	buffered []PoolEvent
}

// holding is the subtree a runner holds: its root, the member and address
// its report goes to, when it was assigned on the service's sequence, the
// children the runner said it started, in order, with their attempts, the
// ones the service cancelled, and whether a child went past the report's
// bound.
type holding struct {
	runner    *Handle
	execution string
	attempt   string
	at        at
	started   int
	children  map[string]string
	order     []string
	cancelled map[string]bool
	overBound bool
}

type serviceState struct {
	s         *Service
	held      map[*Handle]*holding
	roots     map[string]*Handle
	starting  map[string]*start
	takes     map[int]*start
	assigning map[*Handle]*assigning
	refusing  map[*Handle]*start
	killed    map[string]bool
	ended     *memory
	offered   *memory
	seq       int
	labels    int
	reports   int
	awaiting  []chan struct{}
}

// StartService starts the runtime service: the forwarder of its runners'
// events, its pool (which asks the keeper for its uids and spawns the warm
// floor's runners) and its own goroutine, each ending with ctx, which lasts
// as long as the role. A pool that cannot start starts no service.
func StartService(ctx context.Context, o ServiceOptions) (*Service, error) {
	s := &Service{o: o, box: newMailbox[serviceMsg](), ctx: ctx}
	wait := o.forwardWait
	if wait == 0 {
		wait = flushWait
	}
	host, c, boot, count, log := o.Host, o.Credentials, o.Boot, o.Count, o.Log
	s.events = startForwarder(ctx, func(ctx context.Context, events []runnerwire.Event) (reported, string) {
		return host.reportEvents(ctx, c, boot, events, count, log)
	}, wait, log)
	po := PoolOptions{
		ServiceID: c.ServiceID, Boot: boot, Keeper: o.Keeper, Command: o.Command,
		Owner:  func(e PoolEvent) { s.box.Put(serviceMsg{pool: &e}) },
		Events: s.events.Forward,
		Relay:  RelayOptions{Host: host, Count: count}, WatchdogGrace: o.WatchdogGrace, IdleTTL: o.IdleTTL, Log: log,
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
		s: s, held: map[*Handle]*holding{}, roots: map[string]*Handle{}, starting: map[string]*start{},
		takes: map[int]*start{}, assigning: map[*Handle]*assigning{}, refusing: map[*Handle]*start{}, killed: map[string]bool{},
		ended: newMemory(remembered), offered: newMemory(remembered),
	}
	go st.run()
	return s, nil
}

// NewBoot is a fresh boot id, which a service carries on every header
// beside its service id and which every assignment it takes names.
func NewBoot() string { return newID("boot") }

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
	case m.kill != nil:
		m.kill.reply <- st.onKill(m.kill.execution)
	case m.attempts != nil:
		m.attempts <- st.attemptsHeld()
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
// What a handler asks
// ---------------------------------------------------------------------------

// checkStart reads a start's assignment, input and sealed keys as the
// service takes them, or false: the assignment read, naming this service
// and boot, its input the one its digest names and a JSON object, and its
// keys opened under the dispatch seal key as the attempt it names on this
// service. It holds no state, and runs on its caller's goroutine.
func (s *Service) checkStart(token, input, sealed string, now time.Time) (Work, bool) {
	a, err := assignment.Read(token)
	if err != nil || a.Service != s.o.Credentials.ServiceID || a.Boot != s.o.Boot {
		return Work{}, false
	}
	sum := sha256.Sum256([]byte(input))
	if a.InputDigest != "sha256:"+hex.EncodeToString(sum[:]) {
		return Work{}, false
	}
	keys, err := workerauth.OpenAttemptKeys(s.o.Credentials.DispatchSeal, sealed)
	if err != nil {
		return Work{}, false
	}
	if _, names := boundOf(a, keys, ""); !names {
		return Work{}, false
	}
	if _, err := wirejson.Object([]byte(input)); err != nil {
		return Work{}, false
	}
	return Work{Assignment: a, Input: []byte(input), Keys: keys, HostURL: s.o.Credentials.HostURL, Deadline: deadline(a, now)}, true
}

// deadline is a start's one deadline: its assignment's claim_by, never
// further off than claimWindow, on the monotonic clock.
func deadline(a assignment.Assignment, now time.Time) time.Time {
	left := int64(a.ClaimBy) - now.UnixMilli()
	if a.ClaimBy > uint64(1<<62) {
		left = claimWindow.Milliseconds()
	}
	return now.Add(min(max(time.Duration(left)*time.Millisecond, 0), claimWindow))
}

// Start serves a checked start, and answers how; its caller waits past
// the start's deadline for that answer, so nothing is sent after it was
// answered.
func (s *Service) Start(w Work) startAnswer {
	reply := make(chan startAnswer, 1)
	s.box.Put(serviceMsg{start: &start{work: w, reply: reply, resend: true}})
	timer := time.NewTimer(claimWindow + startAnswerRoom)
	defer timer.Stop()
	select {
	case a := <-reply:
		return a
	case <-timer.C:
	case <-s.ctx.Done():
	}
	return startAnswer{outcome: startUnavailable}
}

// errServiceBusy is a caller the service did not answer within callWait.
var errServiceBusy = errors.New("runtime: the service did not answer")

// Kill ends what holds executionID, and answers whether a runner of this
// boot holds or held it.
func (s *Service) Kill(executionID string) (bool, error) {
	reply := make(chan bool, 1)
	s.box.Put(serviceMsg{kill: &killAsk{execution: executionID, reply: reply}})
	return within(s.ctx, reply)
}

// Attempts are every attempt a runner of this boot holds: each subtree's
// root and the children its runner said it started.
func (s *Service) Attempts() ([]string, error) {
	reply := make(chan []string, 1)
	s.box.Put(serviceMsg{attempts: reply})
	return within(s.ctx, reply)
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

func within[T any](ctx context.Context, reply <-chan T) (T, error) {
	timer := time.NewTimer(callWait)
	defer timer.Stop()
	var zero T
	select {
	case v := <-reply:
		return v, nil
	case <-timer.C:
		return zero, errServiceBusy
	case <-ctx.Done():
		return zero, ctx.Err()
	}
}

// Status is the service's status: its pool's runners counted, the memory
// bound its keeper holds each to and the keeper's refusal, beside its
// service, boot and every attempt it holds.
func (s *Service) Status() (workerapi.Status, error) {
	attempts, err := s.Attempts()
	if err != nil {
		return workerapi.Status{}, err
	}
	p := s.pool.Status()
	return workerapi.Status{
		Service: s.o.Credentials.ServiceID, Boot: s.o.Boot, Runners: p.Runners, Attempts: attempts,
		MemoryBytes: p.MemoryBytes, Refusal: p.Refusal,
	}, nil
}

// ---------------------------------------------------------------------------
// Starting
// ---------------------------------------------------------------------------

func (st *serviceState) onStart(s *start) {
	execution := s.work.Assignment.ExecutionID
	if st.roots[execution] != nil || st.starting[execution] != nil {
		s.reply <- startAnswer{outcome: startMalformed}
		return
	}
	st.starting[execution] = s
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
	if e.Runner != nil {
		st.handedOut(e.Runner, execution)
	}
	var refused *KeeperRefused
	switch {
	case st.killed[execution]:
		if e.Runner != nil {
			st.s.pool.Taint(e.Runner.ID(), 0, execution)
		}
		st.answer(s, startAnswer{outcome: startUnavailable})
	case e.Err == nil:
		st.assigning[e.Runner] = &assigning{start: s}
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

// handedOut is a runner the pool handed out again: the pool tells a
// subtree's end before the take that hands its runner out again, so a
// subtree it still holds was never told ended, which the pool's order
// rules out; it is forgotten all the same, so the new subtree never
// inherits it, and logged.
func (st *serviceState) handedOut(runner *Handle, execution string) {
	if h := st.held[runner]; h != nil {
		st.s.o.Log.Warn("runner %s was handed out for %s with no end of %s told; that subtree is forgotten", runner.ID(), execution, h.execution)
		st.forget(h)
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
	case st.killed[execution]:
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
		// holds the memory, as that runner's end: heard already, or awaited.
		if g, told := refusedEnd(a.buffered, d.runner); told {
			st.answerRefused(s, g)
		} else {
			st.refusing[d.runner] = s
		}
	case errors.As(d.err, &unsent) && s.resend:
		st.s.o.Log.Warn("the assign of %s reached nothing of runner %s (%s) and is sent to another", execution, d.runner.ID(), unsent.Reason)
		st.s.pool.Taint(d.runner.ID(), 0, execution)
		s.resend = false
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

// refusedEnd is the end the pool told of runner among events, if it told
// one.
func refusedEnd(events []PoolEvent, runner *Handle) (Gone, bool) {
	for _, e := range events {
		if e.Kind == PoolGone && e.Runner == runner {
			return e.Gone, true
		}
	}
	return Gone{}, false
}

// answerRefused answers a start whose runner's place the keeper refused
// with that refusal, and unavailable for any other end.
func (st *serviceState) answerRefused(s *start, g Gone) {
	if g.Kind == GoneRefused && g.Refusal != nil && !st.killed[s.work.Assignment.ExecutionID] {
		refusal := *g.Refusal
		st.answer(s, startAnswer{outcome: startUnavailable, refusal: &refusal})
		return
	}
	st.answer(s, startAnswer{outcome: startUnavailable})
}

func (st *serviceState) answer(s *start, a startAnswer) {
	execution := s.work.Assignment.ExecutionID
	delete(st.starting, execution)
	delete(st.killed, execution)
	s.reply <- a
}

// hold makes s's work the subtree runner holds, until its end.
func (st *serviceState) hold(runner *Handle, s *start) {
	a := s.work.Assignment
	st.seq++
	st.held[runner] = &holding{
		runner: runner, execution: a.ExecutionID, attempt: a.Attempt,
		at:      at{member: a.Member, hostURL: atHost(a, s.work.HostURL)},
		started: st.seq, children: map[string]string{}, cancelled: map[string]bool{},
	}
	st.roots[a.ExecutionID] = runner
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
		// An unclean completion after a cancel of one of the runner's
		// children ends it with that child's attempt still open at CYFR: it
		// is reported, as an exit is.
		c := e.Message.(runnerwire.Complete)
		if c.ExecutionID != h.execution {
			return
		}
		if !c.Clean && len(h.cancelled) > 0 {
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
// service held.
func (st *serviceState) child(h *holding, execution, attempt string) {
	_, known := h.children[execution]
	switch {
	case known || len(h.children)+2 <= workerwire.MaxReportAttempts:
		if !known {
			h.order = append(h.order, execution)
		}
		h.children[execution] = attempt
		if offered, ok := st.offered.stamp(execution); ok && h.started < offered {
			// A kill offered to every busy runner after this one was
			// assigned reached it: the child is one the service cancelled.
			st.offered.forget(execution)
			h.cancelled[execution] = true
		}
	case h.overBound:
		st.ended.remember(execution, 0)
	default:
		st.s.pool.Taint(h.runner.ID(), st.s.o.ReleaseGraceMs, h.execution)
		st.s.o.Log.Warn("runner %s (%s) started a child past the %d attempts one report can name, and is ended",
			h.runner.ID(), h.execution, workerwire.MaxReportAttempts)
		h.overBound = true
		st.ended.remember(execution, 0)
	}
}

// forget ends h: its root and children are ended for this boot, so a kill
// of any of them is ok from now on.
func (st *serviceState) forget(h *holding) {
	delete(st.held, h.runner)
	if st.roots[h.execution] == h.runner {
		delete(st.roots, h.execution)
	}
	st.ended.remember(h.execution, 0)
	for _, c := range h.order {
		st.ended.remember(c, 0)
	}
}

// ---------------------------------------------------------------------------
// Killing
// ---------------------------------------------------------------------------

func (st *serviceState) onKill(execution string) bool {
	if runner := st.roots[execution]; runner != nil {
		st.s.pool.Taint(runner.ID(), st.s.o.ReleaseGraceMs, execution)
		return true
	}
	for _, h := range st.held {
		if _, holds := h.children[execution]; holds {
			st.s.pool.CancelChildOf(h.runner.ID(), execution)
			h.cancelled[execution] = true
			return true
		}
	}
	if s := st.starting[execution]; s != nil {
		// A runner it is being assigned is tainted now, and a take waiting
		// inside the pool on its runner's spawn withdrawn, either of which
		// ends a runner still waiting for its place, so that place does not
		// hold its turn in the keeper's queue for a start already dead.
		if runner := st.assignedRunner(s); runner != nil {
			st.s.pool.Taint(runner.ID(), st.s.o.ReleaseGraceMs, execution)
		} else {
			st.s.pool.Withdraw(execution)
		}
		st.killed[execution] = true
		return true
	}
	if st.ended.has(execution) {
		return true
	}
	if len(st.held) > 0 {
		// A child a runner started so recently that its word has not
		// arrived is still reached; the kill found no runner holding it, so
		// it is remembered until one says it started it.
		st.s.pool.CancelChild(execution)
		st.seq++
		st.offered.remember(execution, st.seq)
	}
	return false
}

func (st *serviceState) assignedRunner(s *start) *Handle {
	for runner, a := range st.assigning {
		if a.start == s {
			return runner
		}
	}
	return nil
}

// attemptsHeld are every attempt a runner of this boot holds.
func (st *serviceState) attemptsHeld() []string {
	out := []string{}
	for _, h := range st.held {
		out = append(out, heldBy(h)...)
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
// at what one report can name.
func (st *serviceState) report(h *holding, open []string, refusal string, memory *string) {
	attempts := heldBy(h)
	for _, a := range open {
		if !slices.Contains(attempts, a) {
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
		outcome, why := s.o.Host.runnerExited(s.ctx, s.o.Credentials, s.o.Boot, h.at, runner, attempts, refusal, memory, s.o.Count, s.o.Log)
		if outcome != reportedOK {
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

// memory is the last bound ids remembered, the oldest dropped first, each
// with a stamp; an id remembered again keeps its place and takes the new
// stamp, and one forgotten leaves it.
type memory struct {
	bound int
	ids   map[string]memoryEntry
	order []memoryEntry
	gen   int
}

type memoryEntry struct {
	id    string
	stamp int
	gen   int
}

func newMemory(bound int) *memory { return &memory{bound: bound, ids: map[string]memoryEntry{}} }

func (m *memory) remember(id string, stamp int) {
	if e, ok := m.ids[id]; ok {
		e.stamp = stamp
		m.ids[id] = e
		return
	}
	m.gen++
	e := memoryEntry{id: id, stamp: stamp, gen: m.gen}
	m.ids[id] = e
	m.order = append(m.order, e)
	for len(m.ids) > m.bound {
		oldest := m.order[0]
		m.order = m.order[1:]
		if live, ok := m.ids[oldest.id]; ok && live.gen == oldest.gen {
			delete(m.ids, oldest.id)
		}
	}
	if len(m.order) > 2*m.bound {
		live := m.order[:0:0]
		for _, e := range m.order {
			if cur, ok := m.ids[e.id]; ok && cur.gen == e.gen {
				live = append(live, e)
			}
		}
		m.order = live
	}
}

func (m *memory) has(id string) bool { _, ok := m.ids[id]; return ok }

func (m *memory) stamp(id string) (int, bool) {
	e, ok := m.ids[id]
	return e.stamp, ok
}

func (m *memory) forget(id string) { delete(m.ids, id) }
