// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"errors"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// Handler is the service's listener: one POST route for each WorkerAPI
// callback (workerwire.WorkerRoute), the pool route (locuspool.Route), and,
// in the test build alone, the test control; anything else is not_found.
// Its handlers keep nothing between requests: each asks the service, or the
// pool, and waits.
//
// A worker request is verified before its body is read, in the order
// Prima.WorkerAuth documents: exactly one auth header, the header under
// the service's dispatch key, a header naming this service, and a nonce
// seen for the first time within two windows of it, each refused 401. A
// refusal made before the body is read closes the connection, so the
// unread body is never taken for the next request. The body is then read
// up to workerwire.MaxBodyBytes, the whole of it within BodyTimeout (408
// past it, the connection closed); one past the
// bound is refused 413 malformed, and the connection closes once what the
// client still sends of it, up to the bound again, is read and dropped
// within ReadTimeout. A body within the bound is checked against the hash
// its header named (401 bad_mac), and read as its route's callback (400
// unknown_version, then malformed). A start is answered 200 ok, or 200
// malformed for a start the service does not take; 503 unavailable where
// no runner ran it, with the keeper's sentence (message) where the keeper
// refuses runners, and 503 no_memory with what holds the memory (held)
// where the keeper found no room. A kill is answered 200 ok or 200
// not_found, a status 200 with the service's status. An h2c preface is
// closed unanswered: the listener speaks HTTP/1.1 alone.
//
// A handler's panic fails its own request alone: net/http recovers it and
// closes that connection, and a handler holds nothing to leave half
// changed. Nothing a request carries is logged. A worker route's refusal
// is logged by its route and reason, except a request's that sent no single
// auth header (none, or more than one), which is not logged, nor is a
// request on no route: anyone who
// reaches the port can send one, and the image's own health probe
// (apps/locus/health.sh) sends an unsigned status every ten seconds. A
// header that was sent and does not verify is logged: there an operator
// reads a key or a clock that does not match the core's.
func (s *Service) Handler() http.Handler { return handler{s} }

// handler is the service's listener, its Handler.
type handler struct{ s *Service }

func (l handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	now := time.Now()
	path := listener.Route(r)
	switch {
	case listener.Preface(w, r):
	case r.Method == http.MethodPost && path == locuspool.Route:
		l.pool(w, r, now)
	case r.Method == http.MethodPost && strings.HasPrefix(path, "/worker/v1/"):
		l.worker(w, r, path, now)
	case r.Method == http.MethodPost && testControls[path] != nil:
		testControls[path](l.s, w, r)
	default:
		turnAway(w, http.StatusNotFound, "not_found")
	}
}

func (l handler) worker(w http.ResponseWriter, r *http.Request, path string, now time.Time) {
	callback, ok := workerwire.WorkerCallback(path)
	if !ok {
		turnAway(w, http.StatusNotFound, "not_found")
		return
	}
	header, ok := listener.AuthHeader(r)
	if !ok {
		turnAway(w, http.StatusUnauthorized, "malformed")
		return
	}
	v, err := workerauth.VerifyRequestHeader(l.s.o.Credentials.Dispatch, header, now.UnixMilli())
	if err != nil {
		l.refuse(w, r, path, http.StatusUnauthorized, headerRefusal(err), true)
		return
	}
	// The MAC verified under this service's key, so the header is CYFR's;
	// one naming another service was not made for this one.
	if v.Fields["service"] != l.s.o.Credentials.ServiceID {
		l.refuse(w, r, path, http.StatusUnauthorized, "malformed", true)
		return
	}
	if nonce, _ := v.Fields["nonce"].(string); !l.s.o.Nonces.Fresh(nonce, now.UnixMilli()) {
		l.refuse(w, r, path, http.StatusUnauthorized, "replayed", true)
		return
	}
	body, over, err := listener.ReadBody(w, r, workerwire.MaxBodyBytes)
	switch {
	case over:
		w.Header().Set("Connection", "close")
		l.refuse(w, r, path, http.StatusRequestEntityTooLarge, "malformed", false)
		listener.Drain(w, r, workerwire.MaxBodyBytes)
		return
	case err != nil:
		l.unread(w, r, path, err)
		return
	}
	if workerauth.VerifyBody(v.BodyHash, body) != nil {
		l.refuse(w, r, path, http.StatusUnauthorized, "bad_mac", false)
		return
	}
	// The body's version is read before its callback.
	decoded, err := wirejson.Read(body)
	if err != nil {
		l.refuse(w, r, path, http.StatusBadRequest, "malformed", false)
		return
	}
	op, args, err := workerwire.ReadRequestBody(workerapi.Callbacks(), decoded)
	switch {
	case errors.Is(err, workerwire.ErrUnknownVersion):
		l.refuse(w, r, path, http.StatusBadRequest, "unknown_version", false)
		return
	case err != nil || op != callback:
		l.refuse(w, r, path, http.StatusBadRequest, "malformed", false)
		return
	}
	switch callback {
	case "start":
		l.start(w, r, path, args, now)
	case "kill":
		l.kill(w, r, path, args)
	case "status":
		l.status(w, r, path, args)
	}
}

// headerRefusal is the name a header's refusal answers with.
func headerRefusal(err error) string {
	for _, e := range []error{macenvelope.ErrUnknownVersion, macenvelope.ErrMalformed, workerauth.ErrOutsideWindow, workerauth.ErrBadMAC} {
		if errors.Is(err, e) {
			return e.Error()
		}
	}
	return "malformed"
}

func (l handler) start(w http.ResponseWriter, r *http.Request, path string, args map[string]any, now time.Time) {
	token, okToken := args["assignment"].(string)
	input, okInput := args["input"].(string)
	sealed, okSealed := args["sealed_keys"].(string)
	if !okToken || !okInput || !okSealed {
		answer(w, http.StatusOK, workerwire.Error("malformed", nil))
		return
	}
	work, ok := l.s.checkStart(token, input, sealed, now)
	if !ok {
		answer(w, http.StatusOK, workerwire.Error("malformed", nil))
		return
	}
	a := l.s.Start(work)
	switch {
	case a.outcome == startOK:
		answer(w, http.StatusOK, workerwire.Ok(true))
	case a.outcome == startMalformed:
		answer(w, http.StatusOK, workerwire.Error("malformed", nil))
	case a.refusal == nil:
		l.refuse(w, r, path, http.StatusServiceUnavailable, "unavailable", false)
	default:
		// The keeper's sentence is the operator's: CYFR tells the person
		// its own words for the reason, so this line is where an operator
		// reads what the deployment lacks.
		l.s.o.Log.Warn("%s %s refused: %s (%s)", r.Method, path, a.refusal.Reason, a.refusal.Message)
		answer(w, http.StatusServiceUnavailable, workerwire.StartRefusal(*a.refusal))
	}
}

func (l handler) kill(w http.ResponseWriter, r *http.Request, path string, args map[string]any) {
	execution, ok := args["execution_id"].(string)
	if !ok || execution == "" {
		l.refuse(w, r, path, http.StatusBadRequest, "malformed", false)
		return
	}
	found, err := l.s.Kill(execution)
	switch {
	case err != nil:
		l.refuse(w, r, path, http.StatusServiceUnavailable, "unavailable", false)
	case found:
		answer(w, http.StatusOK, workerwire.Ok(true))
	default:
		answer(w, http.StatusOK, workerwire.Error("not_found", nil))
	}
}

func (l handler) status(w http.ResponseWriter, r *http.Request, path string, args map[string]any) {
	if len(args) != 0 {
		l.refuse(w, r, path, http.StatusBadRequest, "malformed", false)
		return
	}
	st, err := l.s.Status()
	if err != nil {
		l.refuse(w, r, path, http.StatusServiceUnavailable, "unavailable", false)
		return
	}
	wire, err := st.Wire()
	if err != nil {
		l.s.o.Log.Error("the service's status is not one its wire carries: %v", err)
		l.refuse(w, r, path, http.StatusServiceUnavailable, "unavailable", false)
		return
	}
	answer(w, http.StatusOK, workerwire.Ok(wire))
}

// refuse answers a refusal by its name, logged by the route and the
// reason. One made before the body was read closes the connection at once
// (turnAway).
func (l handler) refuse(w http.ResponseWriter, r *http.Request, path string, status int, reason string, beforeBody bool) {
	l.s.o.Log.Warn("%s %q refused: %s", r.Method, path, reason)
	if beforeBody {
		turnAway(w, status, reason)
		return
	}
	answer(w, status, workerwire.Error(reason, nil))
}

// turnAway answers a refusal by its name before the body was read, and
// closes the connection at once: the body the caller sent, or has yet to
// send, is never read. It logs nothing; a request on no route or with no
// single auth header goes here alone.
func turnAway(w http.ResponseWriter, status int, reason string) {
	w.Header().Set("Connection", "close")
	answer(w, status, workerwire.Error(reason, nil))
	listener.CloseAfter(w)
}

// answer writes a plain WorkerWire answer, its length declared.
func answer(w http.ResponseWriter, status int, v wirejson.Ordered) {
	body, err := wirejson.Write(v)
	if err != nil {
		status, body = http.StatusInternalServerError, nil
	}
	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

// unread answers a body that could not be read: 408, empty, where its
// time ran out, as Bandit answers it; 400 malformed otherwise. Either
// closes the connection.
func (l handler) unread(w http.ResponseWriter, r *http.Request, path string, err error) {
	var timeout net.Error
	if !errors.As(err, &timeout) || !timeout.Timeout() {
		l.refuse(w, r, path, http.StatusBadRequest, "malformed", true)
		return
	}
	l.s.o.Log.Warn("%s %q refused: the body did not arrive within %d ms", r.Method, path, listener.BodyTimeout.Milliseconds())
	w.Header().Set("Connection", "close")
	w.Header().Set("Content-Length", "0")
	w.WriteHeader(http.StatusRequestTimeout)
	listener.CloseAfter(w)
}
