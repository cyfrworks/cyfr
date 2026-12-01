// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"net/http"
	"strconv"
	"time"

	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
)

// maxHealthBytes is the most of a health request's body read.
const maxHealthBytes = 4096

// contentType is every answer's: lines, each ended by a newline.
const contentType = "application/x-ndjson"

// Handler is the builds service's listener, the service side of the
// builds wire (Prima.BuilderProtocol): its two POST routes and the pool
// route (listener.ServePool), each answered in the builds wire's lines at
// the status the wire gives a refusal's class; anything else is refused
// malformed, as no operation of the service.
//
// A build, in order: a service holding no key refuses unauthorized bad_mac
// before any header; then the one auth header, verified under the request
// key and refused unauthorized and its reason; the header's nonce, kept
// once the header verifies and only then, and refused replayed for as long
// as the header could verify again; a declared length past the request's
// bound, refused malformed unread on a connection that closes; the body
// read within the bound, one that runs past it refused malformed and
// drained before the connection closes, and one that cannot be read
// refused malformed, closed; the body against its hash (bad_mac); the
// request, read strictly (protocol_mismatch for another version, malformed
// for anything else); and its budget, the time to its deadline or the
// ceiling, whichever is less, a deadline passed refused timeout of 0 with
// nothing placed. Every refusal made before the body was read is answered
// at once, before its client sends the body, and the body is then read
// off, up to the request's bound, so the connection serves the next
// request; every other refusal but the bound's leaves it open too. The
// build's owner (Service.own) then hands the handler its refusal, or opens
// a stream of lines, one build a connection, and hands each line once the
// last was taken.
//
// Each write of a stream is bounded on that write, its bound set as it
// starts and never already past: a progress or output line's by the time
// left to the deadline; the terminal line's, and any line's once the
// deadline has passed, by that time, none once past, and terminalBound
// more, as Locus.BuilderService bounds them (an Erlang send timeout of 0
// writes what the socket takes at once, where a Go write deadline already
// past writes nothing). A write that fails ends the handler, and with it
// the build's context: the client is gone.
//
// A handler's panic fails its request alone: net/http recovers it and
// closes its connection, and its build's owner sees its client gone.
// Nothing a request carries is logged: a refusal is logged by its
// operation and class.
func (s *Service) Handler() http.Handler { return handler{s} }

type handler struct{ s *Service }

func (h handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// now is the listener's clock, which a header's window and a budget
	// are read against; arrived is the same instant on this machine's
	// monotonic clock, which a build's deadline is fixed from.
	now, arrived := h.s.o.Now(), time.Now()
	path := listener.Route(r)
	switch {
	case listener.Preface(w, r):
	case r.Method == http.MethodPost && path == builderprotocol.BuildRoute:
		h.build(w, r, now, arrived)
	case r.Method == http.MethodPost && path == builderprotocol.HealthRoute:
		h.health(w, r)
	case r.Method == http.MethodPost && path == locuspool.Route:
		h.pool(w, r, now)
	default:
		h.refuseBeforeBody(w, r, "a request on no route", builderprotocol.Malformed(r.Method+" on this path is no operation of the builds service"))
	}
}

// build serves a build request that arrived at now, the listener's clock,
// and at arrived: its deadline is fixed as it arrived, so the time its body
// takes to come is spent from its budget (Locus.BuilderService).
func (h handler) build(w http.ResponseWriter, r *http.Request, now, arrived time.Time) {
	const op = "a build request"
	unauthorized := func(reason string) {
		h.refuseBeforeBody(w, r, op, builderprotocol.Unauthorized(reason))
	}
	if h.s.o.Key.Zero() {
		unauthorized("bad_mac")
		return
	}
	header, ok := listener.AuthHeader(r)
	if !ok {
		unauthorized("malformed")
		return
	}
	auth, bodyHash, reason := builderprotocol.VerifyHeader(h.s.o.Key, header, now.UnixMilli())
	if reason != "" {
		unauthorized(reason)
		return
	}
	if !h.s.o.Nonces.Fresh(auth.Nonce, now.UnixMilli()) {
		unauthorized("replayed")
		return
	}
	body, ok := h.read(w, r, op, builderprotocol.MaxRequestBytes)
	if !ok {
		return
	}
	if !builderprotocol.VerifyBody(bodyHash, body) {
		h.refuse(w, op, builderprotocol.Unauthorized("bad_mac"))
		return
	}
	req, rerr := builderprotocol.ReadRequest(body)
	if rerr != nil {
		h.refuse(w, op, rerr.Refusal())
		return
	}
	budgetMs := budgetOf(req.Deadline, now.UnixMilli(), h.s.o.TimeoutMs)
	if budgetMs == 0 {
		h.refuse(w, op, builderprotocol.Timeout(0))
		return
	}
	b := build{req: req, budgetMs: budgetMs, deadline: arrived.Add(time.Duration(budgetMs) * time.Millisecond)}
	out := make(chan line)
	go h.s.own(r.Context(), b, out)
	h.answer(w, r, b, out)
}

// answer writes what the build's owner hands, each line answered once the
// socket took it or could not, until the owner is done.
func (h handler) answer(w http.ResponseWriter, r *http.Request, b build, out <-chan line) {
	rc := http.NewResponseController(w)
	answered := false
	for l := range out {
		answered = true
		if l.status != 0 && l.status != http.StatusOK {
			h.s.o.Log.Warn("a build request refused: %s", l.class)
			plain(w, l.status, l.bytes)
			l.taken <- nil
			return
		}
		err := rc.SetWriteDeadline(writeBound(b.deadline, l.terminal))
		if err == nil && l.status == http.StatusOK {
			hd := w.Header()
			hd.Set("Content-Type", contentType)
			// One build a connection: the client's close is its leaving
			// and nothing else.
			hd.Set("Connection", "close")
			w.WriteHeader(http.StatusOK)
		} else if err == nil {
			_, err = w.Write(append(l.bytes, '\n'))
		}
		if err == nil {
			err = rc.Flush()
		}
		l.taken <- err
		if err != nil {
			return
		}
	}
	if !answered && r.Context().Err() == nil {
		// The owner ended with nothing to say, its own failure: the
		// connection closes unanswered, an answer the client never got.
		panic(http.ErrAbortHandler)
	}
}

// writeBound is the instant a write that starts now must end by: the
// deadline, for a line of the stream while it is ahead; for the terminal
// line, and for any line once the deadline has passed, terminalBound past
// the deadline or past now, whichever is later.
func writeBound(deadline time.Time, terminal bool) time.Time {
	now := time.Now()
	if !terminal && now.Before(deadline) {
		return deadline
	}
	if now.After(deadline) {
		deadline = now
	}
	return deadline.Add(terminalBound)
}

// health serves a health request, answered without a key: each
// toolchain, its probe under the request's context.
func (h handler) health(w http.ResponseWriter, r *http.Request) {
	const op = "a health request"
	body, ok := h.read(w, r, op, maxHealthBytes)
	if !ok {
		return
	}
	if rerr := builderprotocol.ReadHealthRequest(body); rerr != nil {
		h.refuse(w, op, rerr.Refusal())
		return
	}
	l, rerr := builderprotocol.EncodeHealth(Toolchains(r.Context()))
	if rerr != nil {
		h.s.o.Log.Error("the health line is not one the wire carries: %s", rerr.Kind)
		h.refuse(w, op, builderprotocol.Unavailable("the builder's toolchains could not be told"))
		return
	}
	plain(w, http.StatusOK, l)
}

// pool serves the builds role's report on the pool wire, refused in the
// builds wire's words: a header unauthorized and its reason; a body past
// its bound, of another version or that does not read, malformed; a
// keeper that does not answer, unavailable.
func (h handler) pool(w http.ResponseWriter, r *http.Request, now time.Time) {
	p := listener.ServePool(w, r, now, listener.PoolOptions{Service: builderprotocol.Service, Key: h.s.poolKey, Ask: h.s.o.Keeper.Ask})
	if p == nil {
		return
	}
	if p.Unencodable != nil {
		h.s.o.Log.Error("the keeper's report is not one the pool wire carries: %v", p.Unencodable)
	}
	var refusal builderprotocol.Refusal
	switch {
	case p.Stage == locuspool.Unauthorized:
		refusal = builderprotocol.Unauthorized(p.Reason.Error())
	case p.Stage == locuspool.TooLarge:
		refusal = builderprotocol.Malformed("the request runs past " + strconv.Itoa(locuspool.MaxRequestBytes) + " bytes")
	case p.Stage == locuspool.BadBody && p.Reason == locuspool.ErrVersion:
		refusal = builderprotocol.Malformed("the request is of another version of the pool wire")
	case p.Stage == locuspool.BadBody:
		refusal = builderprotocol.Malformed("the request does not read")
	default:
		refusal = builderprotocol.Unavailable("the keeper did not answer")
	}
	h.refuse(w, "a pool request", refusal)
	p.After(w, r)
}

// read reads r's body within max bytes, or refuses it as op and answers
// false: a declared length past max unread, and a body that cannot be
// read, each on a connection that closes; one that runs past max as it is
// read once what its client still sends of it is read and dropped.
func (h handler) read(w http.ResponseWriter, r *http.Request, op string, max int) ([]byte, bool) {
	if r.ContentLength > int64(max) {
		w.Header().Set("Connection", "close")
		h.refuse(w, op, (&builderprotocol.ReadError{Kind: "too_large", What: "request", Bytes: r.ContentLength, Max: int64(max)}).Refusal())
		listener.CloseAfter(w)
		return nil, false
	}
	body, over, err := listener.ReadBody(w, r, max)
	switch {
	case over:
		w.Header().Set("Connection", "close")
		n := strconv.Itoa(max)
		h.refuse(w, op, builderprotocol.Malformed("the request runs past "+n+" bytes; at most "+n+" are read"))
		listener.Drain(w, r, max)
		return nil, false
	case err != nil:
		// Its framing is unknown: the connection cannot serve another.
		w.Header().Set("Connection", "close")
		h.refuse(w, op, builderprotocol.Malformed("the body could not be read"))
		listener.CloseAfter(w)
		return nil, false
	}
	return body, true
}

// refuse answers refusal as the one line of the answer, at its class's
// status, logged by op and the refusal's class.
func (h handler) refuse(w http.ResponseWriter, op string, refusal builderprotocol.Refusal) {
	h.s.o.Log.Warn("%s refused: %s", op, refusal.Class())
	l, ok := h.s.encodeRefusal(refusal)
	if !ok {
		panic(http.ErrAbortHandler)
	}
	plain(w, refusal.Status(), l)
}

// refuseBeforeBody answers a request refused as op before its body was
// read, on a connection that stays: answered at once, though its client may
// wait for the answer before it sends the body, then the body read off up
// to the request's bound (listener.Drain), as Locus.BuilderService reads
// it, so a client that writes its whole body before it reads is answered
// where net/http would close on a body past its own 256 KiB and reset the
// client's write; a body read to its end leaves the connection to serve
// the next request.
func (h handler) refuseBeforeBody(w http.ResponseWriter, r *http.Request, op string, refusal builderprotocol.Refusal) {
	_ = http.NewResponseController(w).EnableFullDuplex()
	h.refuse(w, op, refusal)
	listener.Drain(w, r, builderprotocol.MaxRequestBytes)
}

// plain writes a plain answer of one line, its length declared.
func plain(w http.ResponseWriter, status int, l []byte) {
	hd := w.Header()
	hd.Set("Content-Type", contentType)
	hd.Set("Content-Length", strconv.Itoa(len(l)+1))
	w.WriteHeader(status)
	_, _ = w.Write(append(l, '\n'))
}
