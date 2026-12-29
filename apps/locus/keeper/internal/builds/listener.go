// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
)

// maxHealthBytes is the most of a health request's body read.
const maxHealthBytes = 4096

// noAnswer is why a request is refused that the keeper did not answer for.
const noAnswer = "the keeper did not answer"

// contentType is every answer's: lines, each ended by a newline.
const contentType = "application/x-ndjson"

// Handler is the builds service's listener, the service side of the
// builds wire (Prima.BuilderProtocol): its two POST routes and the pool
// route (listener.ServePool), each answered in the builds wire's lines at
// the status the wire gives a refusal's class; anything else is refused
// malformed, as no operation of the service.
//
// A build, in order: the one auth header, whose home the keeper is asked
// after, refused unauthorized and unknown_home for one that is not known
// here and unavailable where the keeper cannot say, and which is then
// verified under that home's request key and refused unauthorized and its
// reason; the header's nonce, kept of its home once the header verifies and
// only then, and refused replayed for as long as the header could verify
// again; a declared length past the request's bound, refused malformed
// unread on a connection that closes; room for the body among what the role
// holds of all requests and its home's share of that, which the build has until
// it is over, refused unavailable where none came in the body's own time, and
// malformed for a body that would hold more than one home may; the body read
// within the bound, one that runs past it refused malformed and drained before
// the connection closes, and one that cannot be read refused malformed, closed;
// the body
// against its hash (bad_mac); the request, read strictly (protocol_mismatch
// for another version, malformed for anything else); and its budget, the
// time to its deadline or the ceiling, whichever is less, a deadline passed
// refused timeout of 0 with nothing placed. Every refusal made before the
// body was read is answered at once, before its client sends the body, and
// the body is then read off, up to the request's bound, so the connection
// serves the next request; every other refusal but the bound's leaves it
// open too. The build's owner (Service.own) then hands the handler its
// refusal, or opens a stream of lines, one build a connection, and hands
// each line once the last was taken.
//
// Each write of a stream is bounded on that write (listener.Writing), its
// bound set as it starts and never already past: a progress or output line's by
// the time left to the deadline; the terminal line's, and any line's once the
// deadline has passed, by that time, none once past, and terminalBound
// more (a Go write deadline already past writes nothing). A write that fails
// ends the handler, and with it the build's context: the client is gone. Every
// other answer has listener.AnswerTimeout. A build whose home is known here no
// more has nothing more read of its client or written to it: a read of its body
// or a write under way ends there, and its connection closes.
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
// takes to come is spent from its budget.
func (h handler) build(w http.ResponseWriter, r *http.Request, now, arrived time.Time) {
	const op = "a build request"
	unauthorized := func(reason string) {
		h.refuseBeforeBody(w, r, op, builderprotocol.Unauthorized(reason))
	}
	header, ok := listener.AuthHeader(r)
	if !ok {
		unauthorized("malformed")
		return
	}
	home, reason := builderprotocol.HomeOf(header, now.UnixMilli())
	if reason != "" {
		unauthorized(reason)
		return
	}
	known, err := h.s.o.Keys.Of(r.Context(), home)
	switch {
	case errors.Is(err, homekeys.ErrUnknown):
		unauthorized(builderprotocol.UnknownHome)
		return
	case err != nil:
		h.refuseBeforeBody(w, r, op, builderprotocol.Unavailable(noAnswer))
		return
	}
	auth, bodyHash, reason := builderprotocol.VerifyHeader(known.Key, header, now.UnixMilli())
	if reason != "" {
		unauthorized(reason)
		return
	}
	if !h.s.o.Nonces.Fresh(auth.Home, auth.Nonce, now.UnixMilli()) {
		unauthorized("replayed")
		return
	}
	// From here on the request goes on only while its home is known by the key
	// it verified under, however long its body takes to come.
	ctx, stop := h.s.whileKnown(r.Context(), auth.Home, known)
	defer stop()
	body, held, ok := h.read(ctx, w, r, op, auth.Home, builderprotocol.MaxRequestBytes)
	if !ok {
		return
	}
	defer held.Return()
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
	b := build{home: auth.Home, req: req, budgetMs: budgetMs, deadline: arrived.Add(time.Duration(budgetMs) * time.Millisecond)}
	out := make(chan line)
	built := held.Keep() // the build has its sources until it is over
	go func() {
		defer built()
		h.s.own(ctx, b, out)
	}()
	h.answer(ctx, w, r, b, out)
	if isUnknownHome(ctx) {
		panic(http.ErrAbortHandler)
	}
}

// answer writes what the build's owner hands, each line answered once the
// socket took it or could not, until the owner is done or ctx, the build's, is
// over: a write under way ends then, and no other starts, though the owner goes
// on until nothing is left of the build.
func (h handler) answer(ctx context.Context, w http.ResponseWriter, r *http.Request, b build, out <-chan line) {
	answered := false
	for {
		var l line
		var more bool
		select {
		case l, more = <-out:
		case <-ctx.Done():
			return
		}
		if !more {
			if !answered && r.Context().Err() == nil {
				// The owner ended with nothing to say, its own failure: the
				// connection closes unanswered, an answer the client never got.
				panic(http.ErrAbortHandler)
			}
			return
		}
		answered = true
		if l.status != 0 && l.status != http.StatusOK {
			h.s.o.Log.Warn("a build request refused: %s", l.class)
			plain(ctx, w, l.status, l.bytes)
			l.taken <- nil
			return
		}
		err := listener.Writing(ctx, w, writeBound(b.deadline, l.terminal), func() error {
			if l.status == http.StatusOK {
				hd := w.Header()
				hd.Set("Content-Type", contentType)
				// One build a connection: the client's close is its leaving
				// and nothing else.
				hd.Set("Connection", "close")
				w.WriteHeader(http.StatusOK)
				return nil
			}
			_, err := w.Write(append(l.bytes, '\n'))
			return err
		})
		l.taken <- err
		if err != nil {
			return
		}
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
	body, _, ok := h.read(r.Context(), w, r, op, "", maxHealthBytes)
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
	plain(r.Context(), w, http.StatusOK, l)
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
		refusal = builderprotocol.Unavailable(noAnswer)
	}
	h.refuse(w, "a pool request", refusal)
	p.After(w, r)
}

// read reads the body of home's request r within max bytes and ctx, the
// request's for as long as its home is known, and the room it has until its
// caller gives it back; or refuses it as op and answers false: one the role has
// no room for, as any refusal before the body; a declared length past max
// unread, and a body that cannot be read, each on a connection that closes; one
// that runs past max as it is read once what its client still sends of it is read
// and dropped; and one that holds more once read than its home may. One whose
// home is known here no more is not answered. A request of no home's, a health
// request, says no more than its connection's own buffers hold: no room is asked
// for it.
func (h handler) read(ctx context.Context, w http.ResponseWriter, r *http.Request, op, home string, max int) ([]byte, *listener.Held, bool) {
	var body []byte
	var held *listener.Held
	var err error
	if home != "" {
		body, held, err = listener.TakeBody(ctx, w, r, h.s.o.Bodies, home, max)
	} else {
		body, err = listener.ReadBody(ctx, w, r, max)
	}
	n := strconv.Itoa(max)
	switch {
	case err == nil:
		return body, held, true
	case isUnknownHome(ctx):
		panic(http.ErrAbortHandler)
	case errors.Is(err, listener.ErrDeclared):
		w.Header().Set("Connection", "close")
		h.refuse(w, op, (&builderprotocol.ReadError{Kind: "too_large", What: "request", Bytes: r.ContentLength, Max: int64(max)}).Refusal())
		listener.CloseAfter(w)
	case errors.Is(err, listener.ErrNoRoom):
		h.refuseBeforeBody(w, r, op, builderprotocol.Unavailable("the builder has no room for the request"))
	case errors.Is(err, listener.ErrOver):
		w.Header().Set("Connection", "close")
		h.refuse(w, op, builderprotocol.Malformed("the request runs past "+n+" bytes; at most "+n+" are read"))
		listener.Drain(w, r, max)
	case errors.Is(err, listener.ErrHeavy):
		h.refuse(w, op, builderprotocol.Malformed("the request holds more values than are read"))
	default:
		// Its framing is unknown: the connection cannot serve another.
		w.Header().Set("Connection", "close")
		h.refuse(w, op, builderprotocol.Malformed("the body could not be read"))
		listener.CloseAfter(w)
	}
	return nil, nil, false
}

// refuse answers refusal as the one line of the answer, at its class's
// status, logged by op and the refusal's class.
func (h handler) refuse(w http.ResponseWriter, op string, refusal builderprotocol.Refusal) {
	h.s.o.Log.Warn("%s refused: %s", op, refusal.Class())
	l, ok := h.s.encodeRefusal(refusal)
	if !ok {
		panic(http.ErrAbortHandler)
	}
	plain(context.Background(), w, refusal.Status(), l)
}

// refuseBeforeBody answers a request refused as op before its body was
// read, on a connection that stays: answered at once, though its client may
// wait for the answer before it sends the body, then the body read off up
// to the request's bound (listener.Drain), so a client that writes its whole
// body before it reads is answered where net/http would close on a body past
// its own 256 KiB and reset the client's write; a body read to its end
// leaves the connection to serve the next request.
func (h handler) refuseBeforeBody(w http.ResponseWriter, r *http.Request, op string, refusal builderprotocol.Refusal) {
	_ = http.NewResponseController(w).EnableFullDuplex()
	h.refuse(w, op, refusal)
	listener.Drain(w, r, builderprotocol.MaxRequestBytes)
}

// plain writes a plain answer of one line.
func plain(ctx context.Context, w http.ResponseWriter, status int, l []byte) {
	_ = listener.Answer(ctx, w, status, contentType, append(l, '\n'))
}
