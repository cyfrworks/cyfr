// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// reportWait is how long the pool route waits for the keeper's report, the
// keeper client's bound for a report.
const reportWait = 5 * time.Second

// pool serves the runtime role's report on the pool wire (Locus.PoolRoute)
// under the service's pool key: the header verified first (401 and its
// reason, the connection closed), then a body declaring more than
// locuspool.MaxRequestBytes refused 413 before any of it is read, one that
// runs past the bound refused 413 once a byte past it is read and the rest
// dropped, the body against its hash (401 bad_mac), its version then its
// rev (400 unknown_version or malformed), and the keeper's report after
// that rev, which a keeper that refuses or does not answer within
// reportWait leaves 503 unavailable. The keeper is asked on a goroutine of
// the route's own, never the handler's: the keeper client is an owner, and
// a panic inside it ends the role.
func (l listener) pool(w http.ResponseWriter, r *http.Request, now time.Time) {
	path := locuspool.Route
	headers := r.Header.Values(workerwire.AuthHeader)
	if len(headers) != 1 {
		l.refuse(w, r, path, http.StatusUnauthorized, "malformed", true)
		return
	}
	bodyHash, err := locuspool.VerifyHeader(l.s.o.Credentials.Pool, headers[0], now.UnixMilli())
	if err != nil {
		l.refuse(w, r, path, http.StatusUnauthorized, poolHeaderRefusal(err), true)
		return
	}
	if declared := r.Header.Get("Content-Length"); declared != "" {
		if n, err := strconv.ParseInt(declared, 10, 64); err == nil && n > locuspool.MaxRequestBytes {
			l.refuse(w, r, path, http.StatusRequestEntityTooLarge, "malformed", true)
			return
		}
	}
	body, over, err := readBounded(w, r, locuspool.MaxRequestBytes)
	switch {
	case over:
		w.Header().Set("Connection", "close")
		l.refuse(w, r, path, http.StatusRequestEntityTooLarge, "malformed", false)
		drain(w, r, locuspool.MaxRequestBytes)
		return
	case err != nil:
		l.refuse(w, r, path, http.StatusBadRequest, "malformed", true)
		return
	}
	if locuspool.VerifyBody(bodyHash, body) != nil {
		l.refuse(w, r, path, http.StatusUnauthorized, "bad_mac", false)
		return
	}
	rev, err := locuspool.ReadRequestBody(body)
	switch {
	case errors.Is(err, locuspool.ErrVersion):
		l.refuse(w, r, path, http.StatusBadRequest, "unknown_version", false)
		return
	case err != nil:
		l.refuse(w, r, path, http.StatusBadRequest, "malformed", false)
		return
	}
	report, ok := l.s.keeperReport(r.Context(), rev)
	if !ok {
		l.refuse(w, r, path, http.StatusServiceUnavailable, "unavailable", false)
		return
	}
	answer, err := locuspool.Answer(report)
	if err != nil {
		l.s.o.Log.Error("the keeper's report is not one the pool wire carries: %v", err)
		l.refuse(w, r, path, http.StatusServiceUnavailable, "unavailable", false)
		return
	}
	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("Content-Length", strconv.Itoa(len(answer)))
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(answer)
}

// poolHeaderRefusal is the name a pool header's refusal answers with.
func poolHeaderRefusal(err error) string {
	for _, e := range []error{macenvelope.ErrUnknownVersion, macenvelope.ErrMalformed, locuspool.ErrOutsideWindow, locuspool.ErrBadMAC} {
		if errors.Is(err, e) {
			return e.Error()
		}
	}
	return "malformed"
}

// keeperReport is the keeper's report of the runtime role's counters after
// rev, in the pool wire's form, asked on a goroutine of its own within
// reportWait; false for a keeper that refuses, answers otherwise, or does
// not answer.
func (s *Service) keeperReport(ctx context.Context, rev uint64) (locuspool.Report, bool) {
	ctx, cancel := context.WithTimeout(ctx, reportWait)
	defer cancel()
	type asked struct {
		reply any
		err   error
	}
	done := make(chan asked, 1)
	go func() {
		reply, err := s.o.Keeper.Ask(ctx, protocol.Request{Type: protocol.TypeReport, After: protocol.AfterRev(rev)})
		done <- asked{reply, err}
	}()
	var a asked
	select {
	case a = <-done:
	case <-ctx.Done():
		return locuspool.Report{}, false
	}
	reported, ok := a.reply.(protocol.Reported)
	if a.err != nil || !ok {
		return locuspool.Report{}, false
	}
	return poolReport(reported.Report), true
}

// poolReport is the keeper's report as the pool wire carries it.
func poolReport(r protocol.Report) locuspool.Report {
	out := locuspool.Report{Boot: r.Boot, Budget: r.Budget, Work: r.Work, Floor: r.Floor, Used: r.Used, Wall: r.Wall, Next: r.Next}
	for _, c := range r.Counters {
		out.Counters = append(out.Counters, locuspool.Counter{
			Rev: c.Rev, Bytes: c.Bytes, MibMs: c.MiBMs, MeasuredMs: c.MeasuredMs, PeakBytes: c.PeakBytes,
			Cap: c.Cap, Machine: c.Machine, Either: c.Either, Day: c.Day, Kind: c.Kind, Athanor: c.Athanor, Subject: c.Subject,
		})
	}
	return out
}
