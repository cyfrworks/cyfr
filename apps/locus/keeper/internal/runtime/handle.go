// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	goruntime "runtime"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/limits"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// RunnerCommand is how a runner is started: the runner program at the path
// the image installs it at, with no argument; its environment is
// RunnerEnvironment's alone.
var RunnerCommand = []string{"/usr/local/bin/cyfr-runner"}

// RunnerPool is the keeper's uid pool every runner is spawned in.
const RunnerPool = "runner"

// The operator's lines for a runner's end, each logged as the keeper tells
// it, before the pool hears it: MemoryBoundLine at warning, for an end the
// keeper read from the runner's own group's counters as its bound
// (protocol.MemoryCap), naming the runner, its bound in bytes, its spawn
// and its exit; and SIGSYSLine at error, for any other end by SIGSYS, a
// system call outside the runner's own filter (cyfr_runner::filter),
// naming the runner, its spawn and its exit. An exit is "status N" or
// "signal NAME".
const (
	MemoryBoundLine = "runner %s was ended at its memory bound of %d bytes (spawn %s, %s)"
	SIGSYSLine      = "runner %s was ended by SIGSYS, a system call outside its filter: a call its list lacks or a guest past its sandbox, either worth a report (spawn %s, %s)"
)

// RunnerEnvironment is the environment the service gives a runner: the id
// it presents in its host calls, and the worker service and boot it
// presents from, which an assignment must name. Nothing else: the keeper
// adds the control and relay descriptors, and no address of CYFR's is among
// them, since the runner reaches CYFR only through its relay.
func RunnerEnvironment(runnerID, serviceID, boot string) map[string]string {
	return map[string]string{
		"RUNTIME_RUNNER_ID":  runnerID,
		"RUNTIME_SERVICE_ID": serviceID,
		"RUNTIME_BOOT_ID":    boot,
	}
}

// Service timings no wire carries.
const (
	// assignWait is the longest an assign of a runner's place waits for
	// the keeper, so a start whose first runner's keeper does not answer
	// has time left to go to another.
	assignWait = 3 * time.Second
	// assignAnswer is how long past a start's deadline its caller waits for
	// the handle's answer to an assign.
	assignAnswer = 500 * time.Millisecond
	// controlDrain is how long a runner's end is held for its control
	// stream to close, so the frames it wrote before it ended reach the
	// owner first.
	controlDrain = time.Second
	// placeMargin is how long past the keeper's own wait for room a place
	// is waited for.
	placeMargin = 5 * time.Second
	// runnerLine is the longest line the service waits for of a runner: an exit's, with
	// runnerwire.MaxOpen ids as CYFR gives them. Of a longer one nothing more is kept.
	runnerLine = 64 << 10
)

// longestSubtree is the longest a subtree runs: no run's timeout passes the
// platform's ceiling, so the watch waits this and the grace at most,
// whatever an assignment's deadline says.
var longestSubtree = func() time.Duration {
	ms, _ := limits.Duration(limits.CeilingTimeout)
	return time.Duration(ms) * time.Millisecond
}()

// placeWait is how long a runner's place is waited for: the keeper's own
// wait for room, then placeMargin.
const placeWait = admission.RoomWait + placeMargin

// Logger is the service's log: its lines carry ids, sizes and reasons,
// never a key, a token, an input, a header or a body.
type Logger interface {
	Info(format string, args ...any)
	Warn(format string, args ...any)
	Error(format string, args ...any)
}

// HandleOptions are what a runner's handle is started with.
type HandleOptions struct {
	// ID is the runner's id, which names its place and which it presents.
	ID string
	// ServiceID and Boot are the worker service and boot it presents from.
	ServiceID, Boot string
	// Keeper runs it.
	Keeper Keeper
	// Command is the program it runs, RunnerCommand when empty.
	Command []string
	// Owner hears what happens to it (HandleEvent); it must not block.
	Owner func(HandleEvent)
	// Events takes each operator event it forwards; it must not block.
	Events func(*Opening, runnerwire.Event)
	// Shared is what its relay has a part in with its service's others.
	Shared *Shared
	// WatchdogGrace is how far past an assignment's deadline it may hold
	// the subtree before it is released (LOCUS_RUNTIME_WATCHDOG_GRACE_MS).
	WatchdogGrace time.Duration
	// Log is the service's log.
	Log Logger
	// Clock is the monotonic clock its events' budget counts by, time.Now
	// when nil.
	Clock func() time.Time
}

// HandleEventKind is what a HandleEvent says.
type HandleEventKind int

const (
	// RunnerPlaced: the keeper placed the runner, with the memory bound it runs
	// under (MemoryBytes, 0 for none).
	RunnerPlaced HandleEventKind = iota + 1
	// RunnerRefused: the keeper refused its place or its spawn (Err); with
	// ReleaseFollows the keeper made something of it first, which it frees
	// unasked, its Released following; without, nothing of it ran and
	// nothing is left.
	RunnerRefused
	// RunnerReady: its control channel attached.
	RunnerReady
	// RunnerMessage: it sent a child, complete or exit (Message). A clean
	// complete whose place the keeper did not make warm again carries Err.
	RunnerMessage
	// RunnerClosed: its end of the control channel closed.
	RunnerClosed
	// RunnerExited: its process ended (Exit).
	RunnerExited
	// RunnerFailed: the handle cannot go on with it (Err): a protocol failure, its
	// relay's, a write's, the keeper's, or the handle's own panic. Its owner
	// retires it.
	RunnerFailed
	// RunnerGiveWay: the keeper asked that it be released if it is idle.
	RunnerGiveWay
	// RunnerWatched: it held its subtree (ExecutionID) past the assignment's
	// deadline and the grace, and was released with no grace.
	RunnerWatched
	// RunnerReleased: nothing of it is left at the keeper; nothing follows.
	// Spawned says a spawn of it was made, so its uid was held: a runner
	// whose place was given up or dropped before its spawn held none.
	RunnerReleased
)

// HandleEvent is one thing a handle tells its owner. It formats as its kind
// and the runner's id alone.
type HandleEvent struct {
	Handle         *Handle
	Kind           HandleEventKind
	MemoryBytes    uint64
	Err            error
	ReleaseFollows bool
	Message        runnerwire.Message
	Exit           protocol.Exited
	ExecutionID    string
	Spawned        bool
}

var handleEventNames = map[HandleEventKind]string{
	RunnerPlaced: "placed", RunnerRefused: "refused", RunnerReady: "ready", RunnerMessage: "message", RunnerClosed: "closed",
	RunnerExited: "exited", RunnerFailed: "failed", RunnerGiveWay: "give way", RunnerWatched: "watched", RunnerReleased: "released",
}

func (e HandleEvent) String() string {
	return "runner " + e.Handle.id + ": " + handleEventNames[e.Kind]
}

// Format is String under every verb.
func (e HandleEvent) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, e.String()) }

// Unsent is an assign none of which reached the runner: it may go to
// another.
type Unsent struct{ Reason string }

func (u *Unsent) Error() string { return "runtime: the assign reached no runner: " + u.Reason }

// ErrHandleFailed answers an assign whose handle did not answer by its
// deadline, or died holding it: it may have reached the runner.
var ErrHandleFailed = errors.New("runtime: the runner's handle did not answer the assign")

// Work is what an assign hands a runner: the assignment read, its input,
// the attempt's opened keys, the opening that started it, which its calls go
// to, and the start's deadline, after which nothing of it is written.
type Work struct {
	Assignment assignment.Assignment
	Input      []byte
	Keys       workerauth.AttemptKeys
	Opening    *Opening
	Deadline   time.Time
	// room is what it holds of what is asked, until its start is answered, or the line
	// that carries it is written where that waits for its runner.
	room *request
}

// String is the work's attempt and the size of its input: no key, token or
// input is shown.
func (w Work) String() string {
	return fmt.Sprintf("work of attempt %s (%d input bytes)", w.Assignment.Attempt, len(w.Input))
}

// Format is String under every verb.
func (w Work) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, w.String()) }

// Handle is the service's handle on one runner: the owner of its place, its
// spawn, its control channel and its relay. One goroutine holds its state;
// Assign, CancelChild, Release and Info ask it.
//
// It places the runner warm and no athanor's, spawns it once placed, and
// tells its owner what happens (HandleEvent). An assign makes the place the
// work's athanor's run before anything of the work is bound, held or
// written, and nothing of the work once the start's deadline has passed; it
// is held until the control channel attaches, then written once the relay
// is bound to the attempt. A clean complete makes the place warm again,
// still that athanor's, before the owner hears it.
//
// Every end is told once and releases what the handle holds: the runner's
// death (Exited, held until its control stream closes, at most
// controlDrain, so its last frames come first), its control channel's end
// (Closed), a write that fails or a relay that ends abnormally while the
// runner lives (Failed), the keeper's channel lost (Failed, then the role
// ends), a release (Released, last), the watch (Watched, then the release),
// and the handle's own panic (Failed, its spawn released with no grace, or
// its place dropped, and its release still told).
type Handle struct {
	id   string
	cmds *mailbox[handleCmd]
	done chan struct{}
}

type handleCmd struct {
	assign  *assignCmd
	cancel  string // a cancel_child's execution id
	release *int64
	info    chan HandleInfo
}

type assignCmd struct {
	work  Work
	reply chan error
}

// HandleInfo is a runner's id and OS pid, as far as known.
type HandleInfo struct {
	ID  string
	PID int
}

// StartHandle starts the handle of the runner o names.
func StartHandle(o HandleOptions) *Handle {
	if o.Clock == nil {
		o.Clock = time.Now
	}
	h := &Handle{id: o.ID, cmds: newMailbox[handleCmd](), done: make(chan struct{})}
	s := &handleState{h: h, o: o, budget: float64(runnerwire.EventBurst), clockZero: o.Clock()}
	go s.run()
	return h
}

// ID is the runner's id.
func (h *Handle) ID() string { return h.id }

func (h *Handle) String() string { return "handle of runner " + h.id }

// Format is String under every verb.
func (h *Handle) Format(f fmt.State, _ rune) { _, _ = io.WriteString(f, h.String()) }

// Done is closed once the handle has ended: its runner released, or its
// own failure handled.
func (h *Handle) Done() <-chan struct{} { return h.done }

// Assign hands the runner w: nil once written or held for the channel's
// attach, *Unsent when none of it reached the runner, ErrHandleFailed when
// the handle did not answer by w's deadline or died holding it, and any
// other error for a write that may have arrived.
func (h *Handle) Assign(w Work) error {
	reply := make(chan error, 1)
	h.cmds.Put(handleCmd{assign: &assignCmd{work: w, reply: reply}})
	timer := time.NewTimer(max(time.Until(w.Deadline), 0) + assignAnswer)
	defer timer.Stop()
	select {
	case err := <-reply:
		return err
	case <-h.done:
		select {
		case err := <-reply:
			return err
		default:
			return &Unsent{Reason: "gone"}
		}
	case <-timer.C:
		return ErrHandleFailed
	}
}

// CancelChild sends the runner a cancel_child for executionID, without
// waiting; one held until the channel attaches is written then.
func (h *Handle) CancelChild(executionID string) {
	h.cmds.Put(handleCmd{cancel: executionID})
}

// Release ends the runner: a term signal, graceMs to report, then the kill.
// A grace is held to what the keeper takes, from none to
// protocol.MaxGraceMs, so every release asked is one the keeper is sent.
func (h *Handle) Release(graceMs int64) {
	graceMs = min(max(graceMs, 0), protocol.MaxGraceMs)
	h.cmds.Put(handleCmd{release: &graceMs})
}

// infoWait is the longest Info waits for its handle, which may be in a
// write or an assign's wait for the keeper.
const infoWait = 5 * time.Second

// Info is the runner's id and OS pid; a handle that has ended, or that does
// not answer within infoWait, answers its id alone.
func (h *Handle) Info() HandleInfo {
	reply := make(chan HandleInfo, 1)
	h.cmds.Put(handleCmd{info: reply})
	timer := time.NewTimer(infoWait)
	defer timer.Stop()
	select {
	case info := <-reply:
		return info
	case <-h.done:
	case <-timer.C:
	}
	return HandleInfo{ID: h.id}
}

// handleState is the handle's goroutine's own.
type handleState struct {
	h *Handle
	o HandleOptions

	ctx    context.Context
	cancel context.CancelFunc

	placing  context.CancelFunc // set while its place is asked for
	placed   chan placeResult
	unplaced error // why the keeper refused its place
	// held is whether the keeper holds a place it made for it that no
	// spawn named and the handle has not dropped.
	held      bool
	spawn     Spawn
	events    chan spawnEvent
	pid       int
	attached  bool
	relay     *relay
	binding   *binding // an assign's, held until the relay starts
	pending   [][]byte // lines held until the channel attaches
	pends     *request // the room of the assign among them
	waiting   []*assignCmd
	athanor   string
	opening   *Opening // the last work's, which its events are of
	buffer    []byte
	closed    bool
	exited    *protocol.Exited
	drain     *time.Timer
	releasing bool // its release asked
	released  bool
	// memoryBytes is the bound of the place the keeper made, 0 for none.
	memoryBytes uint64
	// failedTold is whether its failure was told.
	failedTold bool
	// owed is whether the spawn is owed the word for a data event the
	// handle is reading: a failure in the middle of it gives the word, or
	// the spawn's stream is never read again and its end never comes.
	owed bool
	// handed counts the relay's data events handed to the relay, and
	// relayGiven the words the relay gave for them: those it never took
	// before it ended are given at its end.
	handed     int64
	relayGiven atomic.Int64

	// holds and heldLast are the executions of the subtree the runner holds
	// and of the one it held last, whose events are its own, each with its
	// attempt.
	holds    map[string]string
	heldLast map[string]string
	// vouched is the key each execution it holds was vouched for with: an
	// attempt has one.
	vouched  map[string]string
	holding  string // the root it holds, watched
	watch    *time.Timer
	watchFor string

	// budget is the events its runner has left, counted at budgetAt: whole
	// milliseconds of its clock since clockZero. Each reading is cut to its
	// millisecond, never each gap, so no fraction of one is lost between
	// readings.
	budget    float64
	budgetAt  int64
	clockZero time.Time
	unheld    int
	over      int
}

type placeResult struct {
	placed Placed
	err    error
}

type spawnEvent struct {
	e   keeperclient.Event
	err error
}

// The handle's timers, read by its loop.
type handleTimers struct {
	drain <-chan time.Time
	watch <-chan time.Time
}

// run is the handle's goroutine. A panic in it is the handle's failure:
// recovered here, told as Failed, its runner released with no grace, and its
// release still told once it comes.
func (s *handleState) run() {
	s.ctx, s.cancel = context.WithCancel(context.Background())
	defer close(s.h.done)
	defer func() { s.pends.gone() }()
	defer func() {
		if r := recover(); r != nil {
			s.failed(r)
		}
	}()
	s.place()
	for s.loop() {
	}
	s.end()
}

// place asks for the runner's place, warm and no athanor's, on a goroutine
// of its own, so a release while the keeper has no room gives it up.
func (s *handleState) place() {
	ctx, cancel := context.WithTimeout(s.ctx, placeWait)
	s.placing = cancel
	s.placed = make(chan placeResult, 1)
	go func() {
		p, err := s.o.Keeper.Place(ctx, protocol.Request{ID: s.o.ID, Kind: protocol.KindWarm})
		s.placed <- placeResult{p, err}
	}()
}

// loop handles one thing, and answers false once the handle has ended.
func (s *handleState) loop() bool {
	var t handleTimers
	if s.drain != nil {
		t.drain = s.drain.C
	}
	if s.watch != nil {
		t.watch = s.watch.C
	}
	select {
	case r := <-s.placed:
		s.placed = nil
		s.placing()
		s.placing = nil
		return s.onPlaced(r)
	case <-s.h.cmds.C():
		for _, c := range s.h.cmds.Take() {
			if !s.command(c) {
				return false
			}
		}
	case ev := <-s.events:
		return s.onSpawnEvent(ev)
	case <-s.relayDone():
		s.onRelayEnd()
	case <-t.drain:
		s.drain = nil
		s.flushExited()
	case <-t.watch:
		s.watch = nil
		s.onWatch()
	}
	return true
}

func (s *handleState) relayDone() <-chan struct{} {
	if s.relay == nil {
		return nil
	}
	return s.relay.done
}

// notify tells the owner e. A runner fails once: a later failure is
// logged, not told again.
func (s *handleState) notify(e HandleEvent) {
	if e.Kind == RunnerFailed {
		if s.failedTold {
			s.o.Log.Warn("runner %s failed again: %v", s.o.ID, e.Err)
			return
		}
		s.failedTold = true
	}
	e.Handle = s.h
	s.o.Owner(e)
}

// onPlaced spawns the runner in the place the keeper made, or tells the
// refusal, which leaves nothing of the runner.
func (s *handleState) onPlaced(r placeResult) bool {
	if r.err != nil {
		if s.releasing {
			// A release while its place waited gave the place up.
			s.notify(HandleEvent{Kind: RunnerReleased, Spawned: false})
			return false
		}
		s.unplaced = r.err
		s.notify(HandleEvent{Kind: RunnerRefused, Err: r.err})
		s.answerWaiting()
		return true
	}
	s.held = true
	s.memoryBytes = r.placed.MemoryBytes
	s.notify(HandleEvent{Kind: RunnerPlaced, MemoryBytes: r.placed.MemoryBytes})
	if s.releasing {
		s.drop()
		s.notify(HandleEvent{Kind: RunnerReleased, Spawned: false})
		return false
	}
	command := s.o.Command
	if len(command) == 0 {
		command = RunnerCommand
	}
	sp, err := s.o.Keeper.Spawn(protocol.Request{Place: s.o.ID, Argv: command,
		Env: RunnerEnvironment(s.o.ID, s.o.ServiceID, s.o.Boot), Pool: RunnerPool, Control: true})
	if err != nil {
		s.drop()
		s.unplaced = err
		s.notify(HandleEvent{Kind: RunnerRefused, Err: err})
		s.answerWaiting()
		return true
	}
	// The spawn names the place: what is left of it is the spawn's
	// release.
	s.held = false
	s.spawn = sp
	s.events = make(chan spawnEvent)
	go s.pump(sp)
	s.answerWaiting()
	return true
}

// drop gives up a place no spawn named.
func (s *handleState) drop() {
	if s.held {
		s.held = false
		s.o.Keeper.Drop(s.o.ID)
	}
}

// pump hands the loop the spawn's events in order, until its last.
func (s *handleState) pump(sp Spawn) {
	for {
		e, err := sp.Next(s.ctx)
		select {
		case s.events <- spawnEvent{e, err}:
		case <-s.ctx.Done():
			return
		}
		if err != nil {
			return
		}
	}
}

// answerWaiting answers the assigns that waited for the place.
func (s *handleState) answerWaiting() {
	waiting := s.waiting
	s.waiting = nil
	for _, a := range waiting {
		s.assign(a)
	}
}

// command handles one ask of the handle's, and answers false once the
// handle has ended.
func (s *handleState) command(c handleCmd) bool {
	switch {
	case c.assign != nil:
		if s.placed != nil {
			s.waiting = append(s.waiting, c.assign)
			return true
		}
		s.assign(c.assign)
	case c.cancel != "":
		line, err := runnerwire.Encode(runnerwire.CancelChild{ExecutionID: c.cancel})
		if err != nil {
			return true
		}
		if s.attached {
			if err := s.write(line); err != nil {
				s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("a cancel_child's write failed: %w", err)})
			}
		} else {
			s.pending = append(s.pending, line)
		}
	case c.release != nil:
		return s.release(*c.release)
	case c.info != nil:
		c.info <- HandleInfo{ID: s.o.ID, PID: s.pid}
	}
	return true
}

// assign hands the runner a's work, and answers a. A handle that dies in
// it answers ErrHandleFailed: some of the work may have reached the runner,
// so it is never answered unsent.
func (s *handleState) assign(a *assignCmd) {
	answered := false
	defer func() {
		if !answered {
			a.reply <- ErrHandleFailed
		}
	}()
	err := s.assigned(a.work)
	answered = true
	a.reply <- err
}

func (s *handleState) assigned(w Work) error {
	switch {
	case s.unplaced != nil:
		return &Unsent{Reason: "refused: " + refusalOf(s.unplaced)}
	case s.releasing || s.released || s.spawn == nil:
		return &Unsent{Reason: "gone"}
	case s.attached && s.relay == nil:
		return &Unsent{Reason: "relay closed"}
	}
	// A work no line carries leaves the place as it was.
	line, err := runnerwire.Encode(runnerwire.Assign{Assignment: w.Assignment.Token, Input: w.Input, Keys: w.Keys})
	if err != nil {
		return &Unsent{Reason: "malformed"}
	}
	athanor := w.Assignment.AthanorID
	until := time.Now().Add(assignWait)
	if w.Deadline.Before(until) {
		until = w.Deadline
	}
	if err := s.assignPlace(protocol.KindRun, athanor, until); err != nil {
		return &Unsent{Reason: "assign: " + refusalOf(err)}
	}
	if !time.Now().Before(w.Deadline) {
		return &Unsent{Reason: "past_deadline"}
	}
	s.athanor = athanor
	b := &binding{assignment: w.Assignment, keys: w.Keys, opening: w.Opening}
	if s.relay == nil {
		// Held until the runner attaches, its relay bound first.
		s.binding = b
		s.pending = append(s.pending, line)
		s.pends = w.room.passes()
		s.hold(w)
		return nil
	}
	if err := s.relay.bind(b, min(keeperclient.WriteBound, time.Until(w.Deadline))); err != nil {
		if errors.Is(err, errUntaken) {
			s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("its next work: %w", err)})
		}
		return &Unsent{Reason: "relay: " + err.Error()}
	}
	if err := s.write(line); err != nil {
		if unwritten(err) {
			return &Unsent{Reason: "write refused"}
		}
		// It may have arrived: the runner is held to what it may run, and
		// fails.
		s.hold(w)
		s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("an assign's write failed: %w", err)})
		return err
	}
	s.hold(w)
	return nil
}

// assignPlace makes the runner's place kind, athanor's, waiting for the
// keeper's answer until until.
func (s *handleState) assignPlace(kind, athanor string, until time.Time) error {
	ctx, cancel := context.WithDeadline(s.ctx, until)
	defer cancel()
	reply, err := s.o.Keeper.Ask(ctx, protocol.Request{Type: protocol.TypeAssign, Place: s.o.ID, Kind: kind, Athanor: athanor})
	if err != nil {
		return err
	}
	if _, ok := reply.(protocol.Assigned); !ok {
		return errors.New("the keeper answered the assign with another reply")
	}
	return nil
}

// refusalOf is an error's reason as the keeper or the client spells it.
func refusalOf(err error) string {
	var refusal *keeperclient.Refusal
	switch {
	case errors.As(err, &refusal):
		return refusal.Code
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout"
	default:
		return err.Error()
	}
}

// unwritten is whether a control write failed before any byte of it was
// written: its channel closed or gone, or too many writes waiting.
func unwritten(err error) bool {
	return errors.Is(err, keeperclient.ErrControlClosed) || errors.Is(err, keeperclient.ErrBusy) ||
		errors.Is(err, keeperclient.ErrSpawnDone) || errors.Is(err, keeperclient.ErrChannelLost)
}

// write writes a control line to the runner, within the client's own bound
// (keeperclient.WriteBound): it waits behind nothing that the runner's relay hands
// it.
func (s *handleState) write(line []byte) error {
	return s.spawn.Write(context.Background(), frame.StreamControl, line)
}

// hold makes the work's root the subtree the runner holds, and arms its
// watch: a runner that still holds it the grace past its deadline, on the
// clock the deadline was set on, and never later than the grace past the
// longest a subtree runs, is released.
func (s *handleState) hold(w Work) {
	a := w.Assignment
	s.saidDropped()
	s.opening = w.Opening
	s.holds = map[string]string{a.ExecutionID: a.Attempt}
	s.vouched = map[string]string{}
	s.holding = a.ExecutionID
	s.stopWatch()
	s.watch = time.NewTimer(watchDelay(a.Deadline, time.Now().UnixMilli(), s.o.WatchdogGrace))
	s.watchFor = a.ExecutionID
}

// watchDelay is how long the watch of a subtree whose deadline is
// deadlineMs (CYFR's clock, Unix milliseconds) waits at nowMs: the grace
// past the deadline, at once for one already past it, and never more than
// the grace past the longest a subtree runs, however far the deadline is.
func watchDelay(deadlineMs uint64, nowMs int64, grace time.Duration) time.Duration {
	most := longestSubtree + grace
	left := int64(deadlineMs) - nowMs
	if deadlineMs > uint64(1<<62) || time.Duration(left) > most/time.Millisecond {
		return most
	}
	return min(max(time.Duration(left)*time.Millisecond+grace, 0), most)
}

func (s *handleState) stopWatch() {
	if s.watch != nil {
		s.watch.Stop()
		s.watch = nil
	}
	s.watchFor = ""
}

// onWatch releases a runner that holds its subtree past the deadline and
// the grace.
func (s *handleState) onWatch() {
	execution := s.watchFor
	s.watchFor = ""
	if _, holds := s.holds[execution]; !holds {
		return
	}
	s.o.Log.Warn("runner %s holds %s %d ms past its deadline, and is released", s.o.ID, execution,
		s.o.WatchdogGrace.Milliseconds())
	s.notify(HandleEvent{Kind: RunnerWatched, ExecutionID: execution})
	s.releaseSpawn(0)
}

// release ends the runner with graceMs, and answers false where nothing of
// it is left to wait for.
func (s *handleState) release(graceMs int64) bool {
	if s.releasing {
		return true
	}
	s.releasing = true
	switch {
	case s.placed != nil:
		// Its place still waits for room: given up, nothing spawned.
		s.placing()
		return true
	case s.spawn == nil:
		// Refused: nothing of it was left.
		return false
	}
	s.spawn.Release(graceMs)
	return true
}

func (s *handleState) releaseSpawn(graceMs int64) {
	if s.spawn != nil && !s.releasing {
		s.releasing = true
		s.spawn.Release(graceMs)
	}
}

// onSpawnEvent handles one of the spawn's events, and answers false once
// nothing more of it follows.
func (s *handleState) onSpawnEvent(ev spawnEvent) bool {
	if ev.err != nil {
		// The spawn's last event was read before its release: nothing
		// more of it can come.
		return false
	}
	e := ev.e
	switch e.Kind {
	case keeperclient.EventSpawned:
		s.pid = e.PID
	case keeperclient.EventRefused:
		// One the keeper made something of first is freed by the keeper,
		// unasked, its release following.
		follows := e.SpawnID != ""
		if follows {
			s.releasing = true
		}
		s.notify(HandleEvent{Kind: RunnerRefused, Err: &keeperclient.Refusal{Code: e.Code}, ReleaseFollows: follows})
	case keeperclient.EventAttached:
		s.onAttached()
	case keeperclient.EventData:
		s.onData(e)
	case keeperclient.EventControlClosed:
		if !s.closed {
			s.closed = true
			s.endHold()
			s.notify(HandleEvent{Kind: RunnerClosed})
			s.flushExited()
		}
	case keeperclient.EventRelayClosed:
		if s.relay != nil {
			s.relay.ended()
		}
	case keeperclient.EventRelayFault:
		s.notify(HandleEvent{Kind: RunnerFailed, Err: errors.New("the keeper closed the runner's connection: it sent what the frames refuse")})
	case keeperclient.EventExited:
		exit := e.Exit
		s.logExit(exit)
		s.endHold()
		if s.attached && !s.closed {
			s.exited = &exit
			s.drain = time.NewTimer(controlDrain)
		} else {
			s.notify(HandleEvent{Kind: RunnerExited, Exit: exit})
		}
	case keeperclient.EventGiveWay:
		s.notify(HandleEvent{Kind: RunnerGiveWay})
	case keeperclient.EventChannelLost:
		s.notify(HandleEvent{Kind: RunnerFailed, Err: keeperclient.ErrChannelLost})
		return false
	case keeperclient.EventReleased:
		s.flushExited()
		s.released = true
		s.notify(HandleEvent{Kind: RunnerReleased, Spawned: true})
		return false
	}
	return true
}

// onAttached starts the relay, binds it to an assignment made before the
// attach, and writes what was held for the channel.
func (s *handleState) onAttached() {
	s.attached = true
	s.relay = startRelay(RelayParams{Shared: s.o.Shared, Runner: s.o.ID, Spawn: relayWords{s.spawn, &s.relayGiven}, Log: s.o.Log})
	if s.binding != nil {
		if err := s.relay.bind(s.binding, keeperclient.WriteBound); err != nil {
			s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("the relay refused the held assignment: %w", err)})
		}
		s.binding = nil
	}
	pending := s.pending
	s.pending = nil
	defer s.pends.gone()
	for _, line := range pending {
		if err := s.write(line); err != nil {
			s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("a held control write failed: %w", err)})
			break
		}
	}
	s.notify(HandleEvent{Kind: RunnerReady})
}

// onData takes one data event: control lines are read here, relay bytes by
// the relay, which takes them as it reads them, and the runner's standard
// error is its log.
func (s *handleState) onData(e keeperclient.Event) {
	switch e.Stream {
	case frame.StreamControl:
		s.owed = true
		s.buffer = append(s.buffer, e.Data...)
		s.lines()
		s.owed = false
		s.spawn.Taken()
	case frame.StreamRelay:
		if s.relay != nil {
			s.handed++
			s.relay.deliver(e.Data)
		} else {
			s.spawn.Taken()
		}
	default:
		// The runner is no party the service trusts: each of its lines is
		// quoted, so none ends the log's line or makes another.
		s.owed = true
		for _, line := range splitLog(e.Data) {
			s.o.Log.Info("runner %s: %q", s.o.ID, line)
		}
		s.owed = false
		s.spawn.Taken()
	}
}

// lines reads each whole line of the buffer as one frame from the runner,
// and keeps the partial one after them. A line past the protocol's bound
// before its newline is not a frame either.
func (s *handleState) lines() {
	rest := s.buffer
	for {
		i := bytes.IndexByte(rest, '\n')
		if i < 0 {
			break
		}
		var m runnerwire.Message
		var err error
		s.o.Shared.reading(func() { m, err = runnerwire.Decode(rest[:i]) })
		rest = rest[i+1:]
		switch {
		case err != nil:
			s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("protocol: %w", err)})
		case m.Type().Sender() != runnerwire.Runner:
			s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("protocol: not_a_runner_frame %s", m.Type())})
		default:
			s.heard(m)
		}
	}
	switch {
	case len(rest) > runnerLine:
		s.buffer = nil
		s.notify(HandleEvent{Kind: RunnerFailed, Err: errors.New("protocol: oversize_line")})
	case len(rest) == 0:
		s.buffer = nil
	default:
		s.buffer = append([]byte(nil), rest...)
	}
}

// heard handles one frame the runner may send.
func (s *handleState) heard(m runnerwire.Message) {
	switch m := m.(type) {
	case runnerwire.Event:
		s.forwarded(m)
	case runnerwire.Child:
		s.notify(HandleEvent{Kind: RunnerMessage, Message: m})
		s.joins(m)
	case runnerwire.Recipient:
		s.vouches(m)
	case runnerwire.Complete:
		var unwarmed error
		if m.Clean && s.athanor != "" {
			// The place goes back to rest, still the athanor's, before the
			// owner hears the completion, so the next work's assign follows
			// it; one the keeper does not apply is told with it.
			if err := s.assignPlace(protocol.KindWarm, s.athanor, time.Now().Add(assignWait)); err != nil {
				unwarmed = fmt.Errorf("assign: %s", refusalOf(err))
			}
		}
		s.notify(HandleEvent{Kind: RunnerMessage, Message: m, Err: unwarmed})
		s.completed()
	default:
		s.notify(HandleEvent{Kind: RunnerMessage, Message: m})
		if _, exit := m.(runnerwire.Exit); exit {
			s.stopWatch()
		}
	}
}

// joins has the runner hold the child it says it started, within what one report
// can name. It is the runner's own word: an execution it holds already keeps the
// attempt this service knows it by, and one of another home's is nothing it could
// hold, nor takes the place of one that is (serviceState.child).
func (s *handleState) joins(m runnerwire.Child) {
	_, known := s.holds[m.ExecutionID]
	if s.holds == nil || known || !s.opening.owns(m.ExecutionID) || !s.opening.owns(m.Attempt) {
		return
	}
	if len(s.holds) < workerwire.MaxReportAttempts {
		s.holds[m.ExecutionID] = m.Attempt
	}
}

// vouches answers a runner that asks for the Locus's word for the key it drew for
// an attempt. All that is said of the attempt is what this service knows of it:
// whose the work is that the runner was given, and which attempts of it the
// runner holds. An attempt it does not hold, one of another home's, and a second
// key for one are its own fault or a fault of whoever took it over, and are
// answered nothing: its guest is then told that no credential is there.
func (s *handleState) vouches(m runnerwire.Recipient) {
	attempt, holds := s.holds[m.ExecutionID]
	first, again := s.vouched[m.ExecutionID]
	why := ""
	switch {
	case !holds || attempt != m.Attempt || !s.opening.owns(m.ExecutionID) || !s.opening.owns(m.Attempt):
		why = "for an attempt it does not hold"
	case again && first != m.PublicKey:
		why = "for a second key of one attempt"
	}
	if why != "" {
		s.o.Log.Warn("runner %s asked to be vouched for %s, and is not answered", s.o.ID, why)
		return
	}
	signature, err := s.opening.vouch(m.PublicKey, recipient.Runner{Athanor: s.athanor, Execution: m.ExecutionID, Attempt: attempt,
		Generation: uint64(s.opening.Of.Generation), Service: s.o.ServiceID, Boot: s.o.Boot, Runner: s.o.ID})
	var line []byte
	if err == nil {
		line, err = runnerwire.Encode(runnerwire.Vouched{ExecutionID: m.ExecutionID, Attempt: attempt, Signature: signature})
	}
	if err != nil {
		s.o.Log.Error("runner %s's key was not vouched for: %v", s.o.ID, err)
		return
	}
	s.vouched[m.ExecutionID] = m.PublicKey
	if err := s.write(line); err != nil {
		s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("a vouched's write failed: %w", err)})
	}
}

// completed closes the subtree: its executions are the ones held last, so
// its final events, which may follow the complete, are still its own.
func (s *handleState) completed() {
	s.stopWatch()
	if s.holds == nil {
		return
	}
	s.heldLast = s.holds
	s.holds, s.vouched = nil, nil
	s.holding = ""
	s.saidDropped()
}

// endHold ends the watch with the runner's end, however it came.
func (s *handleState) endHold() { s.stopWatch() }

// logExit logs the operator's line for an end at the runner's memory bound
// or by SIGSYS (MemoryBoundLine, SIGSYSLine), and nothing for any other.
func (s *handleState) logExit(exit protocol.Exited) {
	var how string
	switch {
	case exit.Signal != nil:
		how = "signal " + *exit.Signal
	case exit.Code != nil:
		how = "status " + strconv.Itoa(*exit.Code)
	}
	switch {
	case exit.Memory != nil && *exit.Memory == protocol.MemoryCap:
		s.o.Log.Warn(MemoryBoundLine, s.o.ID, s.memoryBytes, exit.SpawnID, how)
	case exit.Signal != nil && *exit.Signal == "SIGSYS":
		s.o.Log.Error(SIGSYSLine, s.o.ID, exit.SpawnID, how)
	}
}

// forwarded hands the forwarder an event every execution of which is of the
// subtree held now or held last, one naming none only while a subtree is
// held, while the runner's budget has an event left; any other is dropped
// and counted. The subtree is checked before the budget, so an event not
// the runner's spends none of it.
func (s *handleState) forwarded(ev runnerwire.Event) {
	if !s.heldEvent(ev) {
		s.dropped(&s.unheld, "not of a subtree it holds")
		return
	}
	now := s.o.Clock().Sub(s.clockZero).Milliseconds()
	s.budget = min(float64(runnerwire.EventBurst),
		s.budget+float64(now-s.budgetAt)*float64(runnerwire.EventsPerSecond)/1000)
	s.budgetAt = now
	if s.budget < 1 {
		s.dropped(&s.over, fmt.Sprintf("past its budget of %d at once and %d a second",
			runnerwire.EventBurst, runnerwire.EventsPerSecond))
		return
	}
	s.budget--
	if s.o.Events != nil {
		s.o.Events(s.opening, ev)
	}
}

func (s *handleState) heldEvent(ev runnerwire.Event) bool {
	named := ev.Executions()
	if len(named) == 0 {
		return s.holds != nil
	}
	for _, e := range named {
		_, holds := s.holds[e]
		if _, held := s.heldLast[e]; !holds && !held {
			return false
		}
	}
	return true
}

// dropped counts one event dropped, logging the first since the count was
// last said.
func (s *handleState) dropped(count *int, why string) {
	if s.unheld == 0 && s.over == 0 {
		s.o.Log.Warn("runner %s: an event was dropped, %s; how many follows as its subtree begins or ends, or its handle does", s.o.ID, why)
	}
	*count++
}

// saidDropped says how many events were dropped, as a subtree begins and
// ends and as the handle ends.
func (s *handleState) saidDropped() {
	if s.unheld == 0 && s.over == 0 {
		return
	}
	s.o.Log.Warn("runner %s: %d of its events were dropped, %d not of a subtree it held and %d past its budget of %d at once and %d a second",
		s.o.ID, s.unheld+s.over, s.unheld, s.over, runnerwire.EventBurst, runnerwire.EventsPerSecond)
	s.unheld, s.over = 0, 0
}

// flushExited tells a held exit.
func (s *handleState) flushExited() {
	if s.drain != nil {
		s.drain.Stop()
		s.drain = nil
	}
	if s.exited != nil {
		exit := *s.exited
		s.exited = nil
		s.notify(HandleEvent{Kind: RunnerExited, Exit: exit})
	}
}

// onRelayEnd hears the relay stop. One whose runner's end of the stream
// ended is the runner's own end, heard as its channel's close and its
// process's; one that closed the channel or failed fails a runner still
// running.
func (s *handleState) onRelayEnd() {
	cause := s.relay.cause
	s.relay = nil
	s.relayEnded()
	if cause != nil && !s.closed && !s.releasing && !s.released {
		s.notify(HandleEvent{Kind: RunnerFailed, Err: fmt.Errorf("relay: %w", cause)})
	}
}

// failed is the handle's own failure: its panic is told as Failed, never
// with its value, which may carry what the handle held; what it holds is
// released with no grace, and its release is still told.
func (s *handleState) failed(r any) {
	why := "a panic"
	if re, ok := r.(goruntime.Error); ok {
		why = re.Error()
	}
	s.o.Log.Error("runner %s's handle failed (%s); the runner is released", s.o.ID, why)
	s.saidDropped()
	s.notify(HandleEvent{Kind: RunnerFailed, Err: errors.New("the runner's handle failed")})
	if s.spawn != nil && !s.releasing {
		s.releasing = true
		s.spawn.Release(0)
	}
	if s.relay != nil {
		s.relay.stop()
		<-s.relay.done
		s.relay = nil
		s.relayEnded()
	}
	switch {
	case s.placing != nil:
		// A place the keeper made as its wait was given up is dropped.
		s.placing()
		if r := <-s.placed; r.err == nil {
			s.held = true
		}
		s.drop()
		s.notify(HandleEvent{Kind: RunnerReleased, Spawned: false})
	case s.spawn == nil:
		s.drop()
		s.notify(HandleEvent{Kind: RunnerReleased, Spawned: false})
	default:
		if s.owed {
			s.owed = false
			s.spawn.Taken()
		}
		s.heir()
	}
	s.cancel()
}

// heir reads what is left of the spawn once its handle failed, through the
// spawn's one reader, until its release, which is told.
func (s *handleState) heir() {
	for {
		ev := <-s.events
		if ev.err != nil {
			return
		}
		e := ev.e
		switch e.Kind {
		case keeperclient.EventData:
			s.spawn.Taken()
		case keeperclient.EventReleased:
			s.notify(HandleEvent{Kind: RunnerReleased, Spawned: true})
			return
		case keeperclient.EventChannelLost:
			return
		}
	}
}

// relayWords is the spawn as the relay sees it: each word it gives for a
// data event it took is counted, so the handle knows which it never took.
type relayWords struct {
	Spawn
	given *atomic.Int64
}

func (w relayWords) Taken() {
	w.given.Add(1)
	w.Spawn.Taken()
}

// relayEnded gives, once the relay has ended, the word for every data event
// handed to it that it never took: those still in its mailbox as it ended,
// and those handed it after it ended, before the handle heard of its end.
// Each data event of the relay's stream is so given its word exactly once,
// by the relay or here; one not given would stop the spawn's reads.
func (s *handleState) relayEnded() {
	for owed := s.handed - s.relayGiven.Load(); owed > 0; owed-- {
		s.spawn.Taken()
	}
	s.handed = s.relayGiven.Load()
}

// end is the handle's ordinary end: what it holds is released and its
// count of dropped events said.
func (s *handleState) end() {
	s.saidDropped()
	s.stopWatch()
	s.flushExited()
	if s.relay != nil {
		s.relay.stop()
	}
	s.cancel()
	for _, a := range s.waiting {
		a.reply <- &Unsent{Reason: "gone"}
	}
}

// splitLog cuts a runner's standard error into its lines, empty ones
// dropped.
func splitLog(data []byte) []string {
	var out []string
	start := 0
	for i, c := range data {
		if c == '\n' {
			if i > start {
				out = append(out, string(data[start:i]))
			}
			start = i + 1
		}
	}
	if start < len(data) {
		out = append(out, string(data[start:]))
	}
	return out
}
