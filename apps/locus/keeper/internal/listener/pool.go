// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package listener

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// ReportWait is how long the pool route waits for the keeper's report, the
// keeper client's bound for a report.
const ReportWait = 5 * time.Second

// PoolOptions are what a service serves the pool route with.
type PoolOptions struct {
	// Service is the service's name on the pool wire: builds or backends.
	Service string
	// Key is the pool key of a home there (locuspool.HeldPoolKey of the key
	// the service holds of it): homekeys.ErrUnknown for one that is not known
	// here, and another error where nobody can say.
	Key func(ctx context.Context, home string) (macenvelope.Key, error)
	// Ask asks the role's keeper, as its client does.
	Ask func(context.Context, protocol.Request) (any, error)
}

// PoolRefusal is why the pool route refused a request, for its service to
// answer in its own words, then end the request as After says.
type PoolRefusal struct {
	locuspool.Refusal
	// Unread is the read's error, for a body that could not be read
	// (BadBody, ErrMalformed).
	Unread error
	// Unencodable is the keeper's report an answer cannot carry, why the
	// route is Unavailable where the keeper did answer, which the service
	// logs.
	Unencodable error
	// closes is whether the answer closes the connection, which the route
	// has said on the answer's header: every refusal made before the body
	// was read whole, and a body past its bound or that could not be read.
	closes bool
}

// After ends the request once its service has written the refusal: a body
// read past its bound is drained, one never read ends its read at once, and
// any other leaves the connection to serve the next request.
func (p *PoolRefusal) After(w http.ResponseWriter, r *http.Request) {
	switch {
	case p.Stage == locuspool.TooLarge && p.Reason == locuspool.ErrRead:
		Drain(w, r, locuspool.MaxRequestBytes)
	case p.closes:
		CloseAfter(w)
	}
}

// ServePool serves a role's report on the pool wire (Prima.LocusPool), at
// now, in its order: the header first, under the pool key of the home it names,
// whose report it is; then a body
// declaring more than locuspool.MaxRequestBytes, refused before any of it
// is read, or one that runs past the bound as it is read; the body against
// its hash; its version, then its rev; and the keeper's report after that
// rev, asked on a goroutine of the route's own, never the handler's,
// within ReportWait.
// It writes the 200 answer and answers nil, or answers the refusal for its
// service to write, Connection: close already said where it closes.
func ServePool(w http.ResponseWriter, r *http.Request, now time.Time, o PoolOptions) *PoolRefusal {
	refused := func(stage locuspool.Stage, reason error, closes bool) *PoolRefusal {
		if closes {
			w.Header().Set("Connection", "close")
		}
		return &PoolRefusal{Refusal: locuspool.Refusal{Stage: stage, Reason: reason}, closes: closes}
	}
	header, ok := AuthHeader(r)
	if !ok {
		return refused(locuspool.Unauthorized, macenvelope.ErrMalformed, true)
	}
	home, err := locuspool.HomeOf(o.Service, header, now.UnixMilli())
	if err != nil {
		return refused(locuspool.Unauthorized, headerReason(err), true)
	}
	key, err := o.Key(r.Context(), home)
	switch {
	case errors.Is(err, homekeys.ErrUnknown):
		return refused(locuspool.Unauthorized, locuspool.ErrUnknownHome, true)
	case err != nil:
		return refused(locuspool.Unavailable, nil, true)
	}
	bodyHash, err := locuspool.VerifyHeader(o.Service, key, header, now.UnixMilli())
	if err != nil {
		return refused(locuspool.Unauthorized, headerReason(err), true)
	}
	if DeclaredPast(r, locuspool.MaxRequestBytes) {
		return refused(locuspool.TooLarge, locuspool.ErrDeclared, true)
	}
	body, over, err := ReadBody(w, r, locuspool.MaxRequestBytes)
	switch {
	case over:
		return refused(locuspool.TooLarge, locuspool.ErrRead, true)
	case err != nil:
		p := refused(locuspool.BadBody, locuspool.ErrMalformed, true)
		p.Unread = err
		return p
	}
	if locuspool.VerifyBody(bodyHash, body) != nil {
		return refused(locuspool.Unauthorized, locuspool.ErrBadMAC, false)
	}
	rev, err := locuspool.ReadRequestBody(body)
	if err != nil {
		return refused(locuspool.BadBody, err, false)
	}
	report, ok := KeeperReport(r.Context(), o.Ask, home, rev)
	if !ok {
		return refused(locuspool.Unavailable, nil, false)
	}
	answer, err := locuspool.Answer(report)
	if err != nil {
		p := refused(locuspool.Unavailable, nil, false)
		p.Unencodable = err
		return p
	}
	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("Content-Length", strconv.Itoa(len(answer)))
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(answer)
	return nil
}

// headerReason is the reason a pool header's refusal names: the first of
// unknown_version, malformed, outside_window and bad_mac it is.
func headerReason(err error) error {
	for _, e := range []error{macenvelope.ErrUnknownVersion, macenvelope.ErrMalformed, locuspool.ErrOutsideWindow, locuspool.ErrBadMAC} {
		if errors.Is(err, e) {
			return e
		}
	}
	return macenvelope.ErrMalformed
}

// KeeperReport is the keeper's report of the role's counters after rev, in
// the pool wire's form, asked on a goroutine of its own within ReportWait;
// false for a keeper that refuses, answers otherwise, or does not answer, whose
// ask, made once, then goes on by itself until it returns.
// The keeper's client is an owner, and a panic inside it ends the role,
// never a handler.
func KeeperReport(ctx context.Context, ask func(context.Context, protocol.Request) (any, error), home string, rev uint64) (locuspool.Report, bool) {
	ctx, cancel := context.WithTimeout(ctx, ReportWait)
	defer cancel()
	type asked struct {
		reply any
		err   error
	}
	done := make(chan asked, 1)
	go func() {
		reply, err := ask(ctx, protocol.Request{Type: protocol.TypeReport, After: protocol.AfterRev(rev), HomeID: home})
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
			Rev: c.Rev, Bytes: c.Bytes, MibMs: c.MiBMs, MeasuredMs: c.MeasuredMs, CPUMs: c.CPUMs, PeakBytes: c.PeakBytes,
			Cap: c.Cap, Machine: c.Machine, Either: c.Either, Day: c.Day, Kind: c.Kind, Athanor: c.Athanor, Subject: c.Subject,
		})
	}
	return out
}
