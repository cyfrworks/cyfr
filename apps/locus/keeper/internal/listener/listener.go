// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package listener is what the Locus roles' listeners share: the server a
// role's listener is served by, the checks each service makes before it
// reads a request as its own (one auth header, a body within its bound,
// the end of a body refused), and the pool wire's one route (pool.go). It
// answers nothing of its own but the pool route's report: each service
// answers a refusal in its own words, as Locus.Listener and
// Locus.PoolRoute leave it to the Elixir services.
package listener

import (
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// The listener's own figures, which no CYFR file names.
const (
	// ReadTimeout is how long the listener waits for a request's head, and
	// for a connection's next request (ThousandIsland's read_timeout,
	// 60,000 ms), and how long the drain of a body past its bound reads.
	ReadTimeout = 60 * time.Second
	// BodyTimeout is how long a request's whole body may take to arrive
	// once its head is read (Bandit's read_body, 15,000 ms, which reads a
	// declared body in one receive).
	BodyTimeout = 15 * time.Second
	// MaxHeaderBytes bounds a request's line and headers together: Bandit's
	// request line of 10,000 bytes and its 50 headers of 10,000 each.
	MaxHeaderBytes = 10_000 + 50*10_000
)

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

// Preface closes an h2c preface unanswered, nothing written, and says
// whether r was one: a role's listener speaks HTTP/1.1 alone.
func Preface(w http.ResponseWriter, r *http.Request) bool {
	if r.Method != "PRI" || r.ProtoMajor != 2 {
		return false
	}
	if hj, ok := w.(http.Hijacker); ok {
		if conn, _, err := hj.Hijack(); err == nil {
			_ = conn.Close()
		}
	}
	return true
}

// Route is r's path as the request spells it, its query apart: a route is
// matched as it is spelled, never cleaned.
func Route(r *http.Request) string {
	path, _, _ := strings.Cut(r.RequestURI, "?")
	return path
}

// AuthHeader is r's one auth header (macenvelope.AuthHeader), or false for
// a request that has none or more than one.
func AuthHeader(r *http.Request) (string, bool) {
	headers := r.Header.Values(macenvelope.AuthHeader)
	if len(headers) != 1 {
		return "", false
	}
	return headers[0], true
}

// DeclaredPast is whether r declares a body of more than max bytes, which
// a route that refuses it unread refuses before any of it is read.
func DeclaredPast(r *http.Request, max int) bool {
	declared := r.Header.Get("Content-Length")
	if declared == "" {
		return false
	}
	n, err := strconv.ParseInt(declared, 10, 64)
	return err == nil && n > int64(max)
}

// ReadBody is r's body read to max bytes, the whole of it within
// BodyTimeout: over is a body that runs past max as it is read, whatever
// its declared length, of which max and one bytes were read; err is a body
// that could not be read, its time run out or its framing broken.
func ReadBody(w http.ResponseWriter, r *http.Request, max int) (body []byte, over bool, err error) {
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

// CloseAfter ends the read of a request refused before its body was read,
// once its answer is written: net/http would otherwise wait to read a
// small body the caller never sends before it closes the connection. The
// answer must say Connection: close.
func CloseAfter(w http.ResponseWriter) {
	_ = http.NewResponseController(w).SetReadDeadline(time.Now())
}

// Drain sends a refusal, then reads and drops what the client still sends
// of the body, up to max more bytes, under one deadline ReadTimeout from
// now: a refusal that said the connection closes then closes it, and one
// whose body was read to its end leaves the connection to serve the next
// request. A client that writes its whole body before it reads its answer
// so reads the refusal, where a connection closed on unread bytes resets
// under it and loses the answer.
//
// Only a body that did not end has its read ended at once. A body read to
// its end leaves the connection with no deadline of the drain's: net/http
// reads on in the background once a body ends, to see its client leave,
// and takes that read timing out for the client gone, which ends the
// context of every later request on the connection.
func Drain(w http.ResponseWriter, r *http.Request, max int) {
	rc := http.NewResponseController(w)
	_ = rc.Flush()
	_ = rc.SetReadDeadline(time.Now().Add(ReadTimeout))
	body := &endSeen{r: r.Body}
	_, _ = io.CopyN(io.Discard, body, int64(max))
	if body.ended {
		_ = rc.SetReadDeadline(time.Time{})
		return
	}
	_ = rc.SetReadDeadline(time.Now())
}

// endSeen is a body read, which says whether its end was read.
type endSeen struct {
	r     io.Reader
	ended bool
}

func (e *endSeen) Read(p []byte) (int, error) {
	n, err := e.r.Read(p)
	if err == io.EOF {
		e.ended = true
	}
	return n, err
}
