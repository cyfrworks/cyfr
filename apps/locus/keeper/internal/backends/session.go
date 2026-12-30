// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"errors"
	"fmt"
	"runtime"
	"slices"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// stage is how far a session is: admitted (waiting out its key's backoff),
// preparing (its place, its home, its measure), spawning (its spawn asked),
// running (the keeper made it), ended (its process gone), and released (the
// keeper holds nothing of it), or refused (its open refused before any
// process ran, nothing of it held).
type stage int

const (
	stageAdmitted stage = iota
	stagePreparing
	stageSpawning
	stageRunning
	stageEnded
	stageReleased
	stageRefused
)

// cause is why the service ended a session: none where its process ended
// by itself. An ending the service made blames no program (Prima's text,
// "Crashes").
type cause int

const (
	causeNone cause = iota
	causeClose
	causeIdle
	causeOwner // its owner retired or lapsed
	causeHome  // its home reset, retired, over its cap or gone
	causeRemoval
	causeRelay // its relay lost or not attached
	causeStdinTimeout
	causeRoom  // its program waited, and other work needs its place
	causeFault // its own goroutine's recovered panic
)

// session is one lifetime's process: its own goroutine (run) prepares it,
// reads its spawn and tells the table what became of it. The fields below
// out are the table's, read and written under its lock.
type session struct {
	t       *table
	id      string
	owner   *owner
	program lb.Program
	gate    gateKey
	life    lifeKey
	open    lb.Open
	out     *output // framing belongs to run, and publication to the buffers' lock
	// ctx is the session's own, on the role's, ended once the service ends
	// the session or it holds nothing more: its ask for a place waits on it.
	ctx    context.Context
	cancel context.CancelFunc

	stage stage
	home  *home // the kept home it is in, from its admission; nil for none
	// asked gives back the room its open's request had (listener.Held), which
	// the session has until its spawn is asked for, or it is refused before: so
	// many of a home's wait for their places as its requests have room.
	asked    func()
	turn     chan struct{} // the turn to write to its stdin, one write's at a time
	placed   bool
	spawn    Spawn
	cause    cause
	grace    int64
	backoff  <-chan struct{} // closed once its key's backoff has passed; nil for none
	stopped  chan struct{}   // closed once the service ends it
	started  chan struct{}   // closed once its open is answered
	refusal  string
	held     *protocol.Held
	released chan struct{} // closed once nothing of it is held
	lastUse  time.Time
	idle     Timer
	// waits is since when its program waits for its next work, by the last
	// send's word (writing); zero while it works.
	waits time.Time
	crash string // a crash's error, "" for none
}

// run is the session's goroutine: its preparation, then its spawn's events
// until the last. A panic of its own (the framing, masking and buffering of
// what its program writes) is recovered: the service ends the session with
// no grace, as its own ending and no crash, logs one line naming the
// fault's class, and reads its spawn on to its release, so its key is free
// then. A panic inside the table is not: each table method ends the role.
func (s *session) run() {
	if !s.guard(s.prepare) {
		return
	}
	faulted := false
	for {
		e, err := s.spawn.Next(s.t.ctx)
		if err != nil {
			s.t.spawnDone(s)
			return
		}
		if faulted {
			if e.Kind == keeperclient.EventData {
				s.spawn.Taken()
			}
			if e.Kind == keeperclient.EventReleased || e.Kind == keeperclient.EventChannelLost {
				s.t.released(s)
			}
			continue
		}
		if !s.guard(func() bool { s.handle(e); return true }) {
			faulted = true
		}
	}
}

// guard runs step, answering its result, or false once it panicked: the
// fault is the session's own, and the service ends it.
func (s *session) guard(step func() bool) (ok bool) {
	defer func() {
		if r := recover(); r != nil {
			why := "a panic"
			if fault, isRuntime := r.(runtime.Error); isRuntime {
				why = fault.Error()
			}
			s.t.log.Error("session %s failed inside the service (%s): it is ended, and no program is blamed", s.id, why)
			s.t.fault(s)
			ok = false
		}
	}()
	return step()
}

// prepare takes the session from its admission to its spawn, telling the
// table at each step, which may have ended it meanwhile: its key's backoff,
// its place, its kept home made and measured, its spawn. It answers false
// where the open was refused or the session ended before its spawn.
func (s *session) prepare() bool {
	t := s.t
	if s.backoff != nil {
		select {
		case <-s.backoff:
		case <-s.stopped:
		case <-t.ctx.Done():
		}
	}
	req, ok := t.preparing(s)
	if !ok {
		return false
	}
	err := t.keeper.Place(s.ctx, req)
	if !t.placed(s, err) {
		return false
	}
	if s.program.Home == "kept" {
		if !t.homeReady(s) {
			return false
		}
		if s.program.HomeMaxBytes != nil && !t.measureBeforeSpawn(s) {
			return false
		}
	}
	spawnReq, ok := t.spawning(s)
	if !ok {
		return false
	}
	sp, err := t.keeper.Spawn(spawnReq)
	return t.spawnAsked(s, sp, err)
}

// placeRequestLocked is the session's place: of kind program, or terminal
// for a terminal, of its owner's athanor and row, named by its id, under
// its athanor's ceiling where the sync named one, as the table holds it.
func (s *session) placeRequestLocked() protocol.Request {
	kind := protocol.KindProgram
	if s.open.Mode == "terminal" {
		kind = protocol.KindTerminal
	}
	return protocol.Request{ID: s.id, Kind: kind, Athanor: s.owner.athanor, Subject: s.owner.server, AthanorMax: athanorMax(s.owner.ceiling)}
}

// athanorMax is a message's ceiling of its athanor as a keeper's request
// names it, nil for none.
func athanorMax(ceiling uint64) *uint64 {
	if ceiling == 0 {
		return nil
	}
	c := min(ceiling, uint64(protocol.MaxAthanorBytes))
	return &c
}

// handle is one of the spawn's events.
func (s *session) handle(e keeperclient.Event) {
	t := s.t
	switch e.Kind {
	case keeperclient.EventSpawned:
		t.spawned(s)
	case keeperclient.EventRefused:
		t.refused(s, e)
	case keeperclient.EventData:
		switch e.Stream {
		case frame.StreamStdout:
			if t.bufs.stdout(s.out, e.Data) {
				t.lineTooLong(s)
			}
		case frame.StreamStderr:
			t.bufs.stderr(s.out, e.Data)
		}
		s.spawn.Taken()
	case keeperclient.EventHostRefused:
		t.bufs.refused(s.out, e.Refused)
	case keeperclient.EventExited:
		t.exited(s, e)
	case keeperclient.EventRelayFault:
		if !e.ExitAlreadyReported {
			t.relayFault(s, e.Code == keeperclient.RelayStdinTimeout)
		}
	case keeperclient.EventGiveWay:
		t.giveWay(s)
	case keeperclient.EventReleased, keeperclient.EventChannelLost:
		t.released(s)
	}
}

// holds is whether anything of s is held yet, the table's lock its caller's.
func (s *session) holds() bool { return s.stage != stageReleased && s.stage != stageRefused }

// write waits for its turn in the request's context. Once started it keeps
// that turn and the request's room until it writes every frame or a write
// fails. It reports whether a complete frame could have reached the program.
func (s *session) write(ctx context.Context, data []byte, held *listener.Held) (bool, error) {
	if s.spawn == nil {
		return false, errors.New("backends: the session has no spawn")
	}
	select {
	case s.turn <- struct{}{}:
	case <-ctx.Done():
		return false, ctx.Err()
	}
	if err := ctx.Err(); err != nil { // both had come
		<-s.turn
		return false, err
	}
	type result struct {
		delivered bool
		err       error
	}
	wrote, over := make(chan result, 1), held.Keep()
	s.t.running.Add(1)
	go func() {
		defer s.t.running.Done()
		defer over()
		defer func() { <-s.turn }()
		var r result
		for piece := range slices.Chunk(data, frame.MaxPayload) {
			r.err = s.spawn.Write(s.t.ctx, frame.StreamStdin, piece)
			if r.err != nil {
				r.delivered = r.delivered || errors.Is(r.err, keeperclient.ErrStdinMayHaveBeenDelivered)
				break
			}
			r.delivered = true
		}
		wrote <- r
	}()
	select {
	case r := <-wrote:
		return r.delivered, r.err
	case <-ctx.Done():
		return false, ctx.Err()
	}
}

// crashError is a crash's error as a status reports it: `exited
// code=<code> signal=<signal>`, each null where absent.
func crashError(exit protocol.Exited) string {
	code, signal := "null", "null"
	if exit.Code != nil {
		code = fmt.Sprint(*exit.Code)
	}
	if exit.Signal != nil {
		signal = *exit.Signal
	}
	return "exited code=" + code + " signal=" + signal
}

// lineTooLongError is the error of a crash for a line past its bound.
const lineTooLongError = "line too long"
