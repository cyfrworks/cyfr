// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The listener's own figures, which no CYFR file names: each is the
// Elixir listener's dependencies' default until the swap removes it.
const (
	// ReadTimeout is how long the listener waits for a request's head, and
	// for a connection's next request (ThousandIsland's read_timeout,
	// 60,000 ms), and how long the drain of a body past its bound reads.
	ReadTimeout = 60 * time.Second
	// BodyTimeout is how long a request's whole body may take to arrive
	// once its head is read (Bandit's read_body, 15,000 ms, which reads a
	// declared body in one receive); past it the request is answered 408.
	BodyTimeout = 15 * time.Second
	// MaxHeaderBytes bounds a request's line and headers together: Bandit's
	// request line of 10,000 bytes and its 50 headers of 10,000 each.
	MaxHeaderBytes = 10_000 + 50*10_000
)

// Handler is the service's listener (Locus.Runtime.WorkerListener): one
// POST route for each WorkerAPI callback (workerwire.WorkerRoute), the pool
// route (locuspool.Route), and, in the test build alone, the test control;
// anything else is not_found. Its handlers keep nothing between requests:
// each asks the service, or the pool, and waits.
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
// changed. Nothing a request carries is logged: a refusal is logged by its
// route and reason.
func (s *Service) Handler() http.Handler { return listener{s} }

// NewServer is the http.Server a role's listener is served by: HTTP/1.1
// alone, a request's head and a connection's wait for its next request
// each within ReadTimeout, its line and headers within MaxHeaderBytes,
// every request its handler's (an OPTIONS * among them, which net/http
// would otherwise answer itself), and net/http's own lines, a handler's
// recovered panic among them, written to errorLog.
func NewServer(h http.Handler, errorLog *log.Logger) *http.Server {
	return &http.Server{
		Handler: h, ReadHeaderTimeout: ReadTimeout, IdleTimeout: ReadTimeout, MaxHeaderBytes: MaxHeaderBytes,
		DisableGeneralOptionsHandler: true, ErrorLog: errorLog,
	}
}

type listener struct{ s *Service }

func (l listener) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	now := time.Now()
	// The route is matched as the request spells it, its query apart.
	path, _, _ := strings.Cut(r.RequestURI, "?")
	switch {
	case r.Method == "PRI" && r.ProtoMajor == 2:
		unanswered(w)
	case r.Method == http.MethodPost && path == locuspool.Route:
		l.pool(w, r, now)
	case r.Method == http.MethodPost && strings.HasPrefix(path, "/worker/v1/"):
		l.worker(w, r, path, now)
	case r.Method == http.MethodPost && testControls[path] != nil:
		testControls[path](l.s, w, r)
	default:
		l.refuse(w, r, path, http.StatusNotFound, "not_found", true)
	}
}

// unanswered closes the connection with nothing written.
func unanswered(w http.ResponseWriter) {
	if hj, ok := w.(http.Hijacker); ok {
		if conn, _, err := hj.Hijack(); err == nil {
			_ = conn.Close()
		}
	}
}

func (l listener) worker(w http.ResponseWriter, r *http.Request, path string, now time.Time) {
	callback, ok := workerwire.WorkerCallback(path)
	if !ok {
		l.refuse(w, r, path, http.StatusNotFound, "not_found", true)
		return
	}
	headers := r.Header.Values(workerwire.AuthHeader)
	if len(headers) != 1 {
		l.refuse(w, r, path, http.StatusUnauthorized, "malformed", true)
		return
	}
	v, err := workerauth.VerifyRequestHeader(l.s.o.Credentials.Dispatch, headers[0], now.UnixMilli())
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
	body, over, err := readBounded(w, r, workerwire.MaxBodyBytes)
	switch {
	case over:
		w.Header().Set("Connection", "close")
		l.refuse(w, r, path, http.StatusRequestEntityTooLarge, "malformed", false)
		drain(w, r, workerwire.MaxBodyBytes)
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

func (l listener) start(w http.ResponseWriter, r *http.Request, path string, args map[string]any, now time.Time) {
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
	case a.refusal.Reason == "no_memory" && a.refusal.Held != nil:
		l.s.o.Log.Warn("%s %s refused: no_memory", r.Method, path)
		answer(w, http.StatusServiceUnavailable, workerwire.Error("no_memory", map[string]any{"held": a.refusal.Held}))
	default:
		l.s.o.Log.Warn("%s %s refused: unavailable (%s)", r.Method, path, a.refusal.Message)
		answer(w, http.StatusServiceUnavailable, workerwire.Error("unavailable", map[string]any{"message": a.refusal.Message}))
	}
}

func (l listener) kill(w http.ResponseWriter, r *http.Request, path string, args map[string]any) {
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

func (l listener) status(w http.ResponseWriter, r *http.Request, path string, args map[string]any) {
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
// reason. One made before the body was read closes the connection at once:
// the body the caller sent, or has yet to send, is never read.
func (l listener) refuse(w http.ResponseWriter, r *http.Request, path string, status int, reason string, beforeBody bool) {
	l.s.o.Log.Warn("%s %q refused: %s", r.Method, path, reason)
	if beforeBody {
		w.Header().Set("Connection", "close")
	}
	answer(w, status, workerwire.Error(reason, nil))
	if beforeBody {
		// net/http would otherwise wait to read a small body the caller
		// never sends before it closes the connection.
		_ = http.NewResponseController(w).SetReadDeadline(time.Now())
	}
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

// readBounded is r's body read to max bytes, the whole of it within
// BodyTimeout; over is a body that runs past max, whatever its declared
// length.
func readBounded(w http.ResponseWriter, r *http.Request, max int) (body []byte, over bool, err error) {
	_ = http.NewResponseController(w).SetReadDeadline(time.Now().Add(BodyTimeout))
	body, err = io.ReadAll(io.LimitReader(r.Body, int64(max)+1))
	if err != nil {
		return nil, false, err
	}
	if len(body) > max {
		return nil, true, nil
	}
	return body, false, nil
}

// unread answers a body that could not be read: 408, empty, where its
// time ran out, as Bandit answers it; 400 malformed otherwise. Either
// closes the connection.
func (l listener) unread(w http.ResponseWriter, r *http.Request, path string, err error) {
	var timeout net.Error
	if !errors.As(err, &timeout) || !timeout.Timeout() {
		l.refuse(w, r, path, http.StatusBadRequest, "malformed", true)
		return
	}
	l.s.o.Log.Warn("%s %q refused: the body did not arrive within %d ms", r.Method, path, BodyTimeout.Milliseconds())
	w.Header().Set("Connection", "close")
	w.Header().Set("Content-Length", "0")
	w.WriteHeader(http.StatusRequestTimeout)
	_ = http.NewResponseController(w).SetReadDeadline(time.Now())
}

// drain sends a refusal made past the body's bound, then reads and drops
// what the client still sends of the body, up to max more bytes, under one
// deadline ReadTimeout from now; the connection then closes. A client that
// writes its whole body before it reads its answer so reads the refusal,
// where a connection closed on unread bytes resets under it and loses the
// answer.
func drain(w http.ResponseWriter, r *http.Request, max int) {
	rc := http.NewResponseController(w)
	_ = rc.Flush()
	_ = rc.SetReadDeadline(time.Now().Add(ReadTimeout))
	_, _ = io.CopyN(io.Discard, r.Body, int64(max))
	_ = rc.SetReadDeadline(time.Now())
}
