// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"strconv"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// A build's run: its place, its spawn, its standard input fed and ended,
// its standard output read as the output archive and its standard error as
// its log, a piece at a time, each handed on and taken before the next
// read, and its answer once the keeper says nothing of it is left
// (Locus.Keeper.run/3 and Locus.Builder.run/2).

const (
	// Pool is the keeper's uid pool every build is spawned in.
	Pool = "build"
	// placeWait is how long a build's place is waited for: the keeper's
	// own wait for room, then 5 s.
	placeWait = admission.RoomWait + 5*time.Second
	// attachWait is how long a spawn's relay may take to attach: the
	// keeper bounds a stage and a relay's dial at 10 s each
	// (Locus.Keeper's start and attach bounds, 15 s and 10 s).
	attachWait = 25 * time.Second
	// releaseLog is how long a release goes unreported before it is
	// logged, once, and still waited for: retirement after a release, its
	// grace, the kill loop, the wait for the uid's last zombies and the
	// search for what it left.
	releaseLog = 60 * time.Second
	// memoryUnavailable is the keeper's word for any bound it cannot
	// enforce, the memory's or the CPU's.
	memoryUnavailable = "cyfr-locus cannot bound a build's memory and CPU in this container, " +
		"so it runs none: start the builder with the security option " +
		"writable-cgroups=true (Docker Engine 28 or later on a cgroup v2 host " +
		"whose memory and cpu controllers reach the container)"
)

// Unanswered is a build that ends with no terminal line: its client left
// (Cancelled), or its run failed (Failed), which is logged.
type Unanswered struct{ Failed bool }

func (u *Unanswered) Error() string {
	if u.Failed {
		return "builds: the build's run failed"
	}
	return "builds: the build's client left"
}

// Built is a finished build: its files by path, size and digest, in the
// order its archive held them.
type Built struct {
	Language   string
	TargetType string
	Outputs    []builderprotocol.Output
}

// Place makes the place a build of athanor runs in, before it is prepared:
// a build's, under an id of its own, answered once the keeper has room for
// it (Locus.Builder.place/1). It answers the place's id and bound; a
// *Refused, no_memory with the keeper's own account of what holds it, or
// unavailable for anything else; or an *Unanswered when ctx ended first,
// the client gone.
func Place(ctx context.Context, k Keeper, athanor string, log Logger) (string, Placed, error) {
	var raw [8]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", Placed{}, err
	}
	id := "build-" + hex.EncodeToString(raw[:])
	wait, cancel := context.WithTimeout(ctx, placeWait)
	defer cancel()
	placed, err := k.Place(wait, protocol.Request{ID: id, Kind: protocol.KindBuild, Athanor: athanor})
	if err == nil {
		return id, placed, nil
	}
	if ctx.Err() != nil {
		return "", Placed{}, &Unanswered{}
	}
	var refusal *keeperclient.Refusal
	if errors.As(err, &refusal) && refusal.Code == protocol.CodeNoMemory && refusal.Held != nil {
		return "", Placed{}, &Refused{builderprotocol.NoMemory(*refusal.Held)}
	}
	reason := placeFailure(err)
	log.Error("a build's place was not made: %s", reason)
	return "", Placed{}, unavailable("cyfr-locus could not hold the build (" + reason + ")")
}

// placeFailure is the word a place's failure is answered with, as
// Locus.Builder's spawn_failure/1 names its reason.
func placeFailure(err error) string {
	var refusal *keeperclient.Refusal
	var unsendable *keeperclient.Unsendable
	switch {
	case errors.As(err, &refusal):
		return "refused"
	case errors.As(err, &unsendable):
		return "unencodable"
	}
	return "launcher_unavailable"
}

// RunOptions are what a run is given beside its plan.
type RunOptions struct {
	// Place is the place Place made, which the spawn names.
	Place string
	// MemoryBytes is the place's bound, which a build ended at it is
	// refused naming.
	MemoryBytes uint64
	// Deadline is the instant the build ends by, which its caller fixed
	// once, as the request arrived.
	Deadline time.Time
	// BudgetMs is the build's budget, which its timeout refusal names.
	BudgetMs uint64
	// Cap is the builds' slots' cap, which a capacity refusal names.
	Cap uint64
	// Hand hands one line of the build's answer to its client, answered
	// once the client's socket took it or could not: an error is the client
	// gone, and ends the build.
	Hand func(line []byte) error
	// Log is the builder's log.
	Log Logger
}

// Run runs a prepared build in its place and answers it once the keeper
// has said nothing of it is left: its Built; a *Refused, its terminal
// line's; or an *Unanswered, its client gone or its run failed. It gives
// back what it holds on every path before it answers: its spawn released
// and reported so, its standard input's writer joined, and its place,
// named by the spawn and freed at the spawn's release, or dropped where no
// spawn was made. A fault of its own, from its first line on, ends that
// build alone: its spawn released with no grace and waited for, or its
// place dropped where none was asked, and it answers nothing.
func Run(ctx context.Context, k Keeper, plan *Plan, o RunOptions) (built Built, err error) {
	r := &run{ctx: ctx, k: k, plan: plan, o: o, out: newOutputs(plan)}
	defer func() {
		if p := recover(); p != nil {
			o.Log.Error("a build's run failed: %s", fmt.Sprintf("%T", p))
			if r.sp == nil {
				r.drop()
			} else {
				r.stop(&Unanswered{Failed: true})
				r.settle()
			}
			built, err = Built{}, &Unanswered{Failed: true}
		}
		if r.sp != nil {
			r.stopPump()
			r.stopFeed()
			if r.fed != nil {
				<-r.fed
			}
		}
	}()
	if !r.say("preparing", "Preparing source files...") || !r.say("compiling", plan.announce) {
		r.drop()
		return Built{}, &Unanswered{}
	}
	sp, err := k.Spawn(protocol.Request{Place: o.Place, Pool: Pool, Argv: plan.argv, Env: plan.env})
	if err != nil {
		r.drop()
		var unsendable *keeperclient.Unsendable
		reason := "channel_lost"
		if errors.As(err, &unsendable) {
			reason = "unencodable_command"
		}
		o.Log.Error("a build could not be run: %s", reason)
		return Built{}, unavailable("cyfr-locus could not run the build (" + reason + ")")
	}
	r.begin(sp)
	if done := r.wait(); !done {
		r.settle()
	}
	return r.answer()
}

// run is one build's run, owned by the goroutine that called Run.
type run struct {
	ctx  context.Context
	k    Keeper
	plan *Plan
	o    RunOptions
	sp   Spawn

	out    *outputs
	log    logLines
	budget budget

	dropped  bool // the place no spawn named was dropped
	attachBy time.Time
	attached bool
	// attachedLate is a relay that attached only after the exit was heard,
	// its connection open until the keeper's release is told.
	attachedLate bool
	exit         *protocol.Exited
	stdout       uint64
	failure      error // the run's own end, once it stopped or the keeper refused
	stopped      bool  // its release was asked, or the keeper refused it once made
	handLost     bool  // a line was not taken: the client is gone
	logged       bool  // a release not reported within releaseLog was logged
	exitedAt     time.Time
	fedErr       error
	fed          chan error
	stopFeed     context.CancelFunc
	events       chan spawnEvent
	stopPump     context.CancelFunc
}

type spawnEvent struct {
	e   keeperclient.Event
	err error
}

// outputPast is stdout past its bound, said once the build is gone.
type outputPast struct{}

func (outputPast) Error() string { return "builds: the build's output passed its bound" }

// say admits message at stage to the build's log and hands each line it
// makes, answering false once a line was not taken.
func (r *run) say(stage, message string) bool {
	if r.handLost {
		return false
	}
	for _, line := range r.budget.admit(stage, message) {
		if err := r.o.Hand(line); err != nil {
			r.handLost = true
			return false
		}
	}
	return true
}

// drop drops the place no spawn named, once.
func (r *run) drop() {
	if !r.dropped {
		r.dropped = true
		r.k.Drop(r.o.Place)
	}
}

// begin starts sp's two goroutines, the feeder of its standard input and
// the pump of its events, then holds it.
func (r *run) begin(sp Spawn) {
	feedCtx, stopFeed := context.WithCancel(context.Background())
	r.stopFeed = stopFeed
	r.fed = make(chan error, 1)
	go func() { r.fed <- feed(feedCtx, sp, r.plan.archive) }()
	pumpCtx, stopPump := context.WithCancel(context.Background())
	r.stopPump = stopPump
	r.events = make(chan spawnEvent)
	go pump(pumpCtx, sp, r.events)
	r.attachBy = time.Now().Add(attachWait)
	r.sp = sp
}

// pump hands the run sp's events in order, until its last.
func pump(ctx context.Context, sp Spawn, events chan<- spawnEvent) {
	for {
		e, err := sp.Next(ctx)
		select {
		case events <- spawnEvent{e, err}:
		case <-ctx.Done():
			return
		}
		if err != nil {
			return
		}
	}
}

// feed writes the source archive to the build's standard input, a frame at
// a time, then its end.
func feed(ctx context.Context, sp Spawn, archive []byte) error {
	for len(archive) > 0 {
		n := min(len(archive), frame.MaxPayload)
		if err := sp.Write(ctx, frame.StreamStdin, archive[:n]); err != nil {
			return err
		}
		archive = archive[n:]
	}
	return sp.EndStdin(ctx)
}

// wait runs the build until it ends or stops: it answers true once the
// keeper said nothing of it is left, false once it stopped and must be
// settled.
func (r *run) wait() bool {
	for {
		until := r.o.Deadline
		attaching := !r.attached && r.attachBy.Before(until)
		if attaching {
			until = r.attachBy
		}
		// Once its exit is heard, the relay's connection has ended, or it
		// has not attached: no deadline ends the wait for the keeper's word
		// that nothing of it is left. A relay that attaches only after the
		// exit is still read, and its reader stops at the deadline as one
		// read before the exit (Locus.Keeper's releasing wait).
		if r.exit != nil {
			attaching = false
		}
		exited := r.exit != nil && !r.attachedLate
		if exited {
			until = r.exitedAt.Add(releaseLog)
		}
		timer := time.NewTimer(time.Until(until))
		select {
		case ev := <-r.events:
			timer.Stop()
			if done := r.on(ev); done {
				return true
			}
			if r.stopped {
				return false
			}
		case err := <-r.fed:
			timer.Stop()
			r.fed = nil
			r.fedErr = err
			// Only a frame the relay did not take within its bound is a
			// fault, whatever was heard before it: a relay that ended
			// because its build exited without reading all of it fails the
			// write otherwise, and leaves the exit to decide.
			if errors.Is(err, os.ErrDeadlineExceeded) {
				r.stop(stdinTimeout())
				return false
			}
		case <-timer.C:
			if exited {
				r.logUnreleased()
				r.exitedAt = r.exitedAt.Add(24 * time.Hour)
				continue
			}
			if attaching {
				r.stop(unavailable("cyfr-locus could not run the build (attach_timeout)"))
			} else {
				r.stop(&Refused{builderprotocol.Timeout(r.o.BudgetMs)})
			}
			return false
		case <-r.ctx.Done():
			timer.Stop()
			r.stop(&Unanswered{})
			return false
		}
	}
}

// on handles one of the spawn's events, and answers whether it was the
// last.
func (r *run) on(ev spawnEvent) bool {
	if ev.err != nil {
		// Next ends only at the spawn's last event, which is heard first.
		if r.failure == nil {
			r.failure = unavailable("cyfr-locus could not run the build (keeper_down)")
		}
		return true
	}
	e := ev.e
	switch e.Kind {
	case keeperclient.EventAttached:
		r.attached = true
		r.attachedLate = r.exit != nil
	case keeperclient.EventData:
		r.data(e)
		r.sp.Taken()
	case keeperclient.EventExited:
		exit := e.Exit
		r.exit = &exit
		r.exitedAt = time.Now()
	case keeperclient.EventRefused:
		r.refused(e)
		return e.SpawnID == ""
	case keeperclient.EventRelayFault:
		r.stop(unavailable("cyfr-locus could not run the build (relay_protocol)"))
	case keeperclient.EventReleased:
		return true
	case keeperclient.EventChannelLost:
		r.failure = channelLost()
		return true
	}
	return false
}

// refused is the keeper's refusal of the spawn: one it made nothing of is
// answered at once, and one it made only at its release, which no request
// asks for.
func (r *run) refused(e keeperclient.Event) {
	switch e.Code {
	case protocol.CodeCapacity:
		r.failure = &Refused{builderprotocol.Capacity(r.o.Cap)}
	case protocol.CodeMemoryUnavailable:
		r.failure = unavailable(memoryUnavailable)
	default:
		r.o.Log.Error("a build could not be run: the keeper refused it (%s)", e.Code)
		r.failure = unavailable("cyfr-locus could not run the build (" + e.Code + ")")
	}
	if e.SpawnID != "" {
		r.stopped = true
	}
	r.stopFeed()
}

// data is one read of the build's standard output or error: past the
// reader's deadline, or once the run is stopping, nothing more is read of
// it.
func (r *run) data(e keeperclient.Event) {
	if r.stopped {
		return
	}
	if e.Stream == frame.StreamStderr {
		if err := r.log.add(e.Data, func(line string) error {
			if !r.say(stageOutput, line) {
				return errHandLost
			}
			return nil
		}); err != nil {
			r.stop(&Unanswered{})
		}
		return
	}
	if e.Stream != frame.StreamStdout {
		return
	}
	r.stdout += uint64(len(e.Data))
	switch {
	case r.stdout > maxOutputArchiveBytes:
		r.stop(outputPast{})
		return
	case !time.Now().Before(r.o.Deadline):
		r.stop(&Refused{builderprotocol.Timeout(r.o.BudgetMs)})
		return
	}
	say := func(stage, message string) error {
		if !r.say(stage, message) {
			return errHandLost
		}
		return nil
	}
	hand := func(line []byte) error {
		if r.handLost {
			return errHandLost
		}
		if err := r.o.Hand(line); err != nil {
			r.handLost = true
			return errHandLost
		}
		return nil
	}
	// keeperclient and the direct launcher hand one frame's payload an
	// event at most, and an output line carries one frame's bytes at most
	// (outputLineBytes): a longer event is taken a frame's bytes at a time.
	for data := e.Data; len(data) > 0; {
		n := min(len(data), frame.MaxPayload)
		if err := r.out.take(data[:n], say, hand); err != nil {
			if errors.Is(err, errHandLost) {
				r.stop(&Unanswered{})
			} else {
				r.stop(err)
			}
			return
		}
		data = data[n:]
	}
}

var errHandLost = errors.New("builds: a line was not taken")

// stdinTimeout is a stdin frame the relay did not take within its bound.
func stdinTimeout() error {
	return unavailable("cyfr-locus could not run the build (stdin_timeout)")
}

// channelLost is the keeper's channel lost under a build, in the word
// Locus.Keeper tells a waiting run.
func channelLost() error {
	return unavailable("cyfr-locus could not run the build (channel_lost)")
}

// stop ends the build there: its release is asked with no grace, and what
// its relay still carries is taken and dropped until the keeper reports it
// released.
func (r *run) stop(failure error) {
	if r.stopped {
		return
	}
	r.stopped = true
	r.failure = failure
	r.stopFeed()
	r.sp.Release(0)
}

// settle waits, past every bound and the client's leaving, for the keeper
// to say nothing of the stopped build is left, taking what it still sends;
// one release not reported within releaseLog is logged once.
func (r *run) settle() {
	log := time.NewTimer(releaseLog)
	defer log.Stop()
	for {
		select {
		case ev := <-r.events:
			if ev.err != nil {
				return
			}
			switch ev.e.Kind {
			case keeperclient.EventData:
				r.sp.Taken()
			case keeperclient.EventExited:
				exit := ev.e.Exit
				r.exit = &exit
			case keeperclient.EventRefused:
				// The keeper's refusal is the build's answer, whatever the
				// run was doing when it heard (Locus.Keeper's on_keeper).
				r.refused(ev.e)
			case keeperclient.EventChannelLost:
				// So is the channel's loss, which every waiting run hears
				// (Locus.Keeper's channel_closed).
				r.failure = channelLost()
				return
			case keeperclient.EventReleased:
				return
			}
		case err := <-r.fed:
			r.fed, r.fedErr = nil, err
		case <-log.C:
			r.logUnreleased()
		}
	}
}

// logUnreleased logs, once, a release not reported within releaseLog.
func (r *run) logUnreleased() {
	if !r.logged {
		r.logged = true
		r.o.Log.Error("a build's spawn was not reported released within %d ms; the build waits for it",
			releaseLog.Milliseconds())
	}
}

// answer is the build's answer once nothing of it is left, in
// Locus.Keeper's order: the kernel's word on its memory first, whatever the
// run was doing when it heard; then the run's own end; then the exit. The
// log's last line, unended, is handed first, however it ended.
func (r *run) answer() (Built, error) {
	r.stopFeed()
	if r.fed != nil {
		r.fedErr = <-r.fed
		r.fed = nil
	}
	// A stdin frame the relay did not take within its bound is the run's
	// own end however late the feeder told it: after the exit and the
	// release among them.
	if r.failure == nil && errors.Is(r.fedErr, os.ErrDeadlineExceeded) {
		r.failure = stdinTimeout()
	}
	_ = r.log.finish(func(line string) error {
		if !r.say(stageOutput, line) {
			return errHandLost
		}
		return nil
	})
	if r.exit != nil && r.exit.Memory != nil {
		if *r.exit.Memory == protocol.MemoryCap {
			return Built{}, &Refused{builderprotocol.MemoryAt(r.o.MemoryBytes)}
		}
		return Built{}, &Refused{builderprotocol.MemoryBy(*r.exit.Memory)}
	}
	var past outputPast
	var refusedOut *refusedOutput
	switch {
	case r.failure == nil:
	case errors.As(r.failure, &past):
		r.say("compiling", "the build's output passed "+strconv.FormatUint(maxOutputArchiveBytes, 10)+" bytes and was refused")
		return Built{}, &Refused{builderprotocol.FailedSignal("SIGKILL")}
	case errors.As(r.failure, &refusedOut):
		r.say(refusedOut.stage, refusedOut.message)
		return Built{}, &Refused{builderprotocol.FailedStatus(0)}
	default:
		return Built{}, r.failure
	}
	switch {
	case r.exit == nil:
		r.o.Log.Error("a build could not be run: no exit was reported")
		return Built{}, unavailable("cyfr-locus could not run the build (no_exit_reported)")
	case r.exit.Signal != nil:
		return Built{}, &Refused{builderprotocol.FailedSignal(*r.exit.Signal)}
	case r.exit.Code != nil && *r.exit.Code != 0:
		return Built{}, &Refused{builderprotocol.FailedStatus(int64(*r.exit.Code))}
	case r.sp.Cut():
		// A failing exit or a signal, above, is the build's own end, and
		// answered as that whether or not its connection was cut. An exit 0
		// whose connection the client cut under its reader is not the
		// build's: what it wrote was not all read.
		r.o.Log.Error("a build's output was not all read: its connection was closed under its reader")
		return Built{}, unavailable("cyfr-locus could not run the build (output_unread)")
	}
	if r.out.skipped > 0 {
		r.o.Log.Warn("skipped %d non-regular entries in build output", r.out.skipped)
	}
	outputs, err := r.out.end()
	if errors.As(err, &refusedOut) {
		r.say(refusedOut.stage, refusedOut.message)
		return Built{}, &Refused{builderprotocol.FailedStatus(0)}
	}
	return Built{Language: r.plan.language, TargetType: r.plan.targetType, Outputs: outputs}, nil
}
