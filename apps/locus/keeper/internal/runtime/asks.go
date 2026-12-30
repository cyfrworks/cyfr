// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// bodyWithin is how long a home has to send a question, once it has asked, the wait for
// its room among it (Shared.within).
const bodyWithin = 30 * time.Second

const (
	// maxKill is the longest kill, whose one id is short, and killHolds what one holds as
	// it is served, some 8,000 bytes measured.
	maxKill   = 512
	killHolds = 9 << 10
	// waitHolds is what a question holds that waits for its room, unread, 14,000 bytes
	// measured.
	waitHolds = 16 << 10
	// startHolds is what a start holds beside its text, which it has once, while it waits
	// for a runner, and startSettles how long it may wait in the room it came in.
	startHolds   = 16 << 10
	startSettles = 50 * time.Millisecond
	// The places there are for each: for a home's starts, the longest there may be; for its
	// kills, one of every runner it may have; and for 16 that wait.
	startsRoom = 4 * (workerwire.MaxBodyBytes + startHolds)
	killsRoom  = 4 * 96 * killHolds
	waitsRoom  = 4 * 16 * waitHolds
)

// questionValues is the most values a question's envelope has: v, op, args and theirs.
const questionValues = 16

// askPool is the one question of a home's that is not a WorkerAPI callback:
// what its runs used of this machine (contracts/vectors/locus_pool.json).
const askPool = "pool"

// Serve answers what o's home asks over its stream: each WorkerAPI callback,
// and the role's report. It keeps nothing between questions: each asks the
// service, or the pool, and waits.
//
// Whose the question is was settled by the hello of the stream it came by,
// so what it names is o's home's or nothing's. A question longer than any of
// its kind is answered 413 malformed unread, and one that found no room in time, or gave
// its up as it stood still, 503 unavailable (question). One is read as its callback
// (400 unknown_version, then malformed; 404 not_found for one there is not).
// A start is answered 200 ok, or 200 malformed for a start the service does
// not take; 503 unavailable where no runner ran it, with the keeper's
// sentence (message) where the keeper refused it, or no_memory with what
// holds the memory (held) where the keeper found no room. A kill is answered
// 200 ok or 200 not_found, a status 200 with the service's status.
//
// The work for a question ends with whoever waits for it (stream.Asked's
// Context), and its answer is written for as long as the opening lasts.
//
// Nothing a question carries is logged; a refusal is, by the home, the
// callback and the reason.
func (s *Service) Serve(o *Opening, a *stream.Asked) {
	if a.Header != "" {
		// A header says whose a call is, and what a home asks is its own.
		a.Header = ""
		s.refuse(o, a, http.StatusBadRequest, "malformed")
		return
	}
	if a.Op == askPool {
		s.servePool(o, a)
		return
	}
	known := false
	for _, c := range workerapi.Callbacks() {
		known = known || c == a.Op
	}
	if !known {
		s.refuse(o, a, http.StatusNotFound, "not_found")
		return
	}
	if a.Op == "kill" && a.Bytes <= maxKill {
		s.kill(o, a)
		return
	}
	now := time.Now()
	body, room, ok := s.question(o, a, workerwire.MaxBodyBytes)
	if !ok {
		return
	}
	began := false
	defer func() {
		if !began {
			room.gone()
		}
	}()
	var args map[string]any
	s.shared.reading(func() { args, ok = s.envelope(o, a, body) })
	if !ok {
		return
	}
	switch a.Op {
	case "start":
		began = s.serveStart(o, a, args, now, room)
	case "kill":
		s.serveKill(o, a, args)
	default:
		s.serveStatus(o, a, args)
	}
}

// question reads what a asks, of max bytes at the most, and answers it with the room it
// has while it comes, its caller's to give back; or refuses it. All of it is charged
// before any of it is read. One that finds no room waits for it in one of the places there
// are for that, and one that has none, or gives up what it has, is answered 503.
func (s *Service) question(o *Opening, a *stream.Asked, max int) (body []byte, room *request, ok bool) {
	if a.Bytes > uint64(max) {
		s.refuse(o, a, http.StatusRequestEntityTooLarge, "malformed")
		return nil, nil, false
	}
	ctx, cancel := context.WithTimeout(a.Context(), s.shared.within)
	defer cancel()
	asks, gives := s.shared.asks, func(*request) { cancel() }
	// why is why it ends, where not because something else took what it had.
	why := func(or *workerapi.Refusal) *workerapi.Refusal {
		if errors.Is(ctx.Err(), context.Canceled) {
			return &gaveWay
		}
		return or
	}
	if room = asks.now(o.Home, asks.questionHolds(int(a.Bytes)), gives); room == nil {
		full := &noRoom
		if waits := s.shared.waits.take(o.Home, waitHolds, cancel); waits != nil {
			room, _ = asks.take(ctx, o.Home, asks.questionHolds(int(a.Bytes)), gives)
			waits.gone()
			full = &noneCame
		}
		if room == nil {
			s.unheard(o, a, why(full))
			return nil, nil, false
		}
	}
	body, err := a.Question(ctx, func() { room.goes(nil) })
	if err != nil {
		room.gone()
		s.unheard(o, a, why(&neverCame))
		return nil, nil, false
	}
	room.stays()
	return body, room, true
}

// kill reads a kill and serves it. It has a place of its own and waits for none, so it is
// served whatever its home sends or runs, and whatever another does.
func (s *Service) kill(o *Opening, a *stream.Asked) {
	ctx, cancel := context.WithTimeout(a.Context(), s.shared.within)
	defer cancel()
	place := s.shared.kills.take(o.Home, killHolds, cancel)
	if place == nil {
		s.unheard(o, a, nil)
		return
	}
	defer place.gone()
	body, err := a.Question(ctx, func() {})
	if err != nil {
		s.unheard(o, a, nil)
		return
	}
	if args, ok := s.envelope(o, a, body); ok {
		s.serveKill(o, a, args)
	}
}

// envelope is what a question's body asks, its version read before its callback; or false
// for one that is refused.
func (s *Service) envelope(o *Opening, a *stream.Asked, body []byte) (map[string]any, bool) {
	decoded, err := wirejson.Outline(body, 2, questionValues, questionValues)
	if err != nil {
		s.refuse(o, a, http.StatusBadRequest, "malformed")
		return nil, false
	}
	op, args, err := workerwire.ReadRequestBody(workerapi.Callbacks(), decoded)
	switch {
	case errors.Is(err, workerwire.ErrUnknownVersion):
		s.refuse(o, a, http.StatusBadRequest, "unknown_version")
	case err != nil || op != a.Op:
		s.refuse(o, a, http.StatusBadRequest, "malformed")
	default:
		return args, true
	}
	return nil, false
}

// Why a start is refused before it had a runner, of which nothing ran: its home has as many
// here as it may, no room came for it, it gave what it had to what waited for that, or its
// text did not come. To its home all are one reason, and each has its own sentence for the
// operator.
var (
	noRoom    = workerapi.Refusal{Reason: "no_room", Message: "this Locus holds as many starts of the home as it may, and ran nothing of this one"}
	noneCame  = workerapi.Refusal{Reason: "no_room", Message: "this Locus found no room for the start in time, and ran nothing of it"}
	gaveWay   = workerapi.Refusal{Reason: "no_room", Message: "the start gave way to others that waited for its room, and this Locus ran nothing of it"}
	neverCame = workerapi.Refusal{Reason: "no_room", Message: "the start did not come whole, and this Locus ran nothing of it"}
)

// unheard refuses a question that was not read whole, where its home waits for it still. A
// start is told that it never began, and why, since an answer without a reason says nothing
// of that.
func (s *Service) unheard(o *Opening, a *stream.Asked, why *workerapi.Refusal) {
	if a.Context().Err() == nil {
		if a.Op == "start" {
			s.o.Log.Warn("%s's start refused: %s (%s)", o.Home, why.Reason, why.Message)
			s.answer(o, a, http.StatusServiceUnavailable, workerwire.StartRefusal(*why))
			return
		}
		s.refuse(o, a, http.StatusServiceUnavailable, "unavailable")
		return
	}
	s.o.Log.Warn("%s's %.32q was not heard whole", o.Home, a.Op)
}

func (s *Service) serveStart(o *Opening, a *stream.Asked, args map[string]any, now time.Time, room *request) (began bool) {
	token, okToken := args["assignment"].(string)
	input, okInput := args["input"].(string)
	sealed, okSealed := args["sealed_keys"].(string)
	if !okToken || !okInput || !okSealed {
		s.answer(o, a, http.StatusOK, workerwire.Error("malformed", nil))
		return false
	}
	var work Work
	var ok bool
	s.shared.reading(func() { work, ok = s.checkStart(o, token, input, sealed, now) })
	if !ok {
		s.answer(o, a, http.StatusOK, workerwire.Error("malformed", nil))
		return false
	}
	came := s.Start(a.Context(), work, room)
	switch {
	case came.outcome == startOK:
		s.answer(o, a, http.StatusOK, workerwire.Ok(true))
	case came.outcome == startMalformed:
		s.answer(o, a, http.StatusOK, workerwire.Error("malformed", nil))
	case came.refusal == nil:
		s.refuse(o, a, http.StatusServiceUnavailable, "unavailable")
	default:
		// The keeper's sentence is the operator's: CYFR tells the person its
		// own words for the reason, so this line is where an operator reads
		// what the deployment lacks.
		s.o.Log.Warn("%s's start refused: %s (%s)", o.Home, came.refusal.Reason, came.refusal.Message)
		s.answer(o, a, http.StatusServiceUnavailable, workerwire.StartRefusal(*came.refusal))
	}
	return true
}

func (s *Service) serveKill(o *Opening, a *stream.Asked, args map[string]any) {
	execution, ok := args["execution_id"].(string)
	if !ok || execution == "" {
		s.refuse(o, a, http.StatusBadRequest, "malformed")
		return
	}
	found, err := s.Kill(a.Context(), o, execution)
	switch {
	case err != nil:
		s.refuse(o, a, http.StatusServiceUnavailable, "unavailable")
	case found:
		s.answer(o, a, http.StatusOK, workerwire.Ok(true))
	default:
		s.answer(o, a, http.StatusOK, workerwire.Error("not_found", nil))
	}
}

func (s *Service) serveStatus(o *Opening, a *stream.Asked, args map[string]any) {
	if len(args) != 0 {
		s.refuse(o, a, http.StatusBadRequest, "malformed")
		return
	}
	st, err := s.Status(a.Context(), o)
	if err != nil {
		s.refuse(o, a, http.StatusServiceUnavailable, "unavailable")
		return
	}
	wire, err := st.Wire()
	if err != nil {
		s.o.Log.Error("the service's status is not one its wire carries: %v", err)
		s.refuse(o, a, http.StatusServiceUnavailable, "unavailable")
		return
	}
	s.answer(o, a, http.StatusOK, workerwire.Ok(wire))
}

// servePool answers the role's report after the rev o's home asks after, of that
// home alone: the keeper leaves every other's counters out of it. One asked for
// of a keeper that refuses or does not answer is 503 unavailable.
func (s *Service) servePool(o *Opening, a *stream.Asked) {
	body, room, ok := s.question(o, a, locuspool.MaxRequestBytes)
	if !ok {
		return
	}
	defer room.gone()
	rev, err := locuspool.ReadRequestBody(body)
	switch {
	case errors.Is(err, locuspool.ErrVersion):
		s.refuse(o, a, http.StatusBadRequest, "unknown_version")
		return
	case err != nil:
		s.refuse(o, a, http.StatusBadRequest, "malformed")
		return
	}
	report, ok := s.report(a.Context(), o, rev)
	if !ok {
		s.refuse(o, a, http.StatusServiceUnavailable, "unavailable")
		return
	}
	answer, err := locuspool.Answer(report)
	if err != nil {
		s.o.Log.Error("the keeper's report is not one the pool wire carries: %v", err)
		s.refuse(o, a, http.StatusServiceUnavailable, "unavailable")
		return
	}
	_ = a.Answer(o.ctx, http.StatusOK, answer)
}

// report asks the keeper for its report after rev, in one of o's places for
// that, for as long as ctx says that somebody waits for it. The place is given
// up once the keeper lets go of the question, and not before: it may hold one
// for longer than anybody waits.
func (s *Service) report(ctx context.Context, o *Opening, rev uint64) (locuspool.Report, bool) {
	ctx, cancel := context.WithTimeout(ctx, listener.ReportWait)
	defer cancel()
	select {
	case o.reports <- struct{}{}:
	case <-ctx.Done():
		return locuspool.Report{}, false
	}
	return listener.KeeperReport(ctx, func(ctx context.Context, req protocol.Request) (any, error) {
		defer func() { <-o.reports }()
		return s.o.Keeper.Ask(ctx, req)
	}, o.Home, rev)
}

// refuse answers a refusal by its name, logged by the callback and the
// reason.
func (s *Service) refuse(o *Opening, a *stream.Asked, status int, reason string) {
	s.o.Log.Warn("%s's %.32q refused: %s", o.Home, a.Op, reason)
	s.answer(o, a, status, workerwire.Error(reason, nil))
}

// answer answers v. A home that left hears nothing.
func (s *Service) answer(o *Opening, a *stream.Asked, status int, v wirejson.Ordered) {
	body, err := wirejson.Write(v)
	if err != nil {
		status, body = http.StatusInternalServerError, nil
	}
	_ = a.Answer(o.ctx, status, body)
}
