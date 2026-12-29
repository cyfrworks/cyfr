// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// bodyWithin is how long a home has to send a question, once it has asked.
const bodyWithin = 30 * time.Second

// askPool is the one question of a home's that is not a WorkerAPI callback:
// what its runs used of this machine (contracts/vectors/locus_pool.json).
const askPool = "pool"

// Serve answers what o's home asks over its stream: each WorkerAPI callback,
// and the role's report. It keeps nothing between questions: each asks the
// service, or the pool, and waits.
//
// Whose the question is was settled by the hello of the stream it came by,
// so what it names is o's home's or nothing's. A question longer than any of
// its kind is answered 413 malformed unread. One is read as its callback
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
	now := time.Now()
	body, ok := s.question(o, a, workerwire.MaxBodyBytes)
	if !ok {
		return
	}
	// The body's version is read before its callback.
	decoded, err := wirejson.Read(body)
	if err != nil {
		s.refuse(o, a, http.StatusBadRequest, "malformed")
		return
	}
	op, args, err := workerwire.ReadRequestBody(workerapi.Callbacks(), decoded)
	switch {
	case errors.Is(err, workerwire.ErrUnknownVersion):
		s.refuse(o, a, http.StatusBadRequest, "unknown_version")
	case err != nil || op != a.Op:
		s.refuse(o, a, http.StatusBadRequest, "malformed")
	case op == "start":
		s.serveStart(o, a, args, now)
	case op == "kill":
		s.serveKill(o, a, args)
	default:
		s.serveStatus(o, a, args)
	}
}

// question reads what a asks, of max bytes at the most, or refuses it.
func (s *Service) question(o *Opening, a *stream.Asked, max int) ([]byte, bool) {
	ctx, cancel := context.WithTimeout(a.Context(), bodyWithin)
	defer cancel()
	body, fits, err := a.Question(ctx, max)
	switch {
	case !fits:
		s.refuse(o, a, http.StatusRequestEntityTooLarge, "malformed")
	case err != nil:
		s.o.Log.Warn("%s's %s was not heard whole", o.Home, a.Op)
	}
	return body, fits && err == nil
}

func (s *Service) serveStart(o *Opening, a *stream.Asked, args map[string]any, now time.Time) {
	token, okToken := args["assignment"].(string)
	input, okInput := args["input"].(string)
	sealed, okSealed := args["sealed_keys"].(string)
	if !okToken || !okInput || !okSealed {
		s.answer(o, a, http.StatusOK, workerwire.Error("malformed", nil))
		return
	}
	work, ok := s.checkStart(o, token, input, sealed, now)
	if !ok {
		s.answer(o, a, http.StatusOK, workerwire.Error("malformed", nil))
		return
	}
	came := s.Start(a.Context(), work)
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

// servePool answers the role's report after the rev o's home asks after: the
// counters of its own athanors and those of no athanor, the fresh runners',
// alone. One asked for of a keeper that refuses or does not answer is 503
// unavailable.
func (s *Service) servePool(o *Opening, a *stream.Asked) {
	body, ok := s.question(o, a, locuspool.MaxRequestBytes)
	if !ok {
		return
	}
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
	var its []locuspool.Counter
	for _, c := range report.Counters {
		if c.Athanor == "" || strings.HasPrefix(c.Athanor, o.Home+"/") {
			its = append(its, c)
		}
	}
	report.Counters = its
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
	}, rev)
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
