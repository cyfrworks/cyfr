// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package listener is what the Locus roles' listeners share: the server a
// role's listener is served by, the checks each service makes before it
// reads a request as its own (one auth header, a body within its bound,
// the end of a body refused), the room a request's body has of its role
// (held.go), how long a body may be read and an answer written (this file and
// answer.go), and the pool wire's one route (pool.go). It says nothing of its
// own but the pool route's report: each service answers a refusal in its own
// words.
//
// What is held for a request is held no longer for what its client leaves undone:
// a body has BodyTimeout to come, room for it included, and an answer
// AnswerTimeout to be taken. Each ends at once, too, when the context it is given
// does, which for a request of a home is over with what the home is known by.
package listener

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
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
	// declared body in one receive), the wait for room to hold it included.
	BodyTimeout = 15 * time.Second
	// AnswerTimeout is how long an answer may take to be taken whole: as long
	// as a body may to come, and longer than CYFR waits for one once it is
	// due (10,000 ms).
	AnswerTimeout = 15 * time.Second
	// MaxHeaderBytes bounds a request's line and headers together: Bandit's
	// request line of 10,000 bytes and its 50 headers of 10,000 each.
	MaxHeaderBytes = 10_000 + 50*10_000
)

// Server is the server a role's listener is served by.
type Server struct{ *http.Server }

// Serve serves ln until it fails or is closed, and answers why.
func (s *Server) Serve(ln net.Listener) error { return s.Server.Serve(accepting{ln}) }

// ServeTLS serves ln, each connection of which is taken by config first, until it
// fails or is closed, and answers why.
func (s *Server) ServeTLS(ln net.Listener, config *tls.Config) error {
	return s.Server.Serve(tls.NewListener(accepting{ln}, config))
}

// NewServer is the server a role's listener is served by: HTTP/1.1
// alone, a request's head and a connection's wait for its next request
// each within ReadTimeout, its line and headers within MaxHeaderBytes,
// every request its handler's (an OPTIONS * among them, which net/http
// would otherwise answer itself), and net/http's own lines, a handler's
// recovered panic among them, written to errorLog.
//
// What is written on a connection is bounded from each request's head, by
// AnswerTimeout, so that an answer of net/http's own has its time too. A
// handler's has a time of its own from when it is written (Answer, Writing), and
// neither is left for the next request.
func NewServer(h http.Handler, errorLog *log.Logger) *Server {
	return &Server{&http.Server{
		Handler: h, ReadHeaderTimeout: ReadTimeout, IdleTimeout: ReadTimeout, WriteTimeout: AnswerTimeout, MaxHeaderBytes: MaxHeaderBytes,
		DisableGeneralOptionsHandler: true, ErrorLog: errorLog,
	}}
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

// Why a body was not read whole, beside one that could not be read: its time or
// its context over, or its framing broken.
var (
	// ErrDeclared is a body that declares more than its bound, of which nothing
	// was read.
	ErrDeclared = errors.New("listener: the body declares more than its bound")
	// ErrOver is one that ran past its bound as it was read, whatever its
	// declared length, of which its bound and one bytes were read.
	ErrOver = errors.New("listener: the body runs past its bound")
)

// ReadBody is r's body read to max bytes, the whole of it within BodyTimeout and
// no longer than ctx lasts. It is asked no room for, so it is for a body of no
// more than its connection's own buffers hold: any other is taken (TakeBody).
func ReadBody(ctx context.Context, w http.ResponseWriter, r *http.Request, max int) ([]byte, error) {
	return readBody(ctx, w, r, max, time.Now().Add(BodyTimeout))
}

func readBody(ctx context.Context, w http.ResponseWriter, r *http.Request, max int, by time.Time) ([]byte, error) {
	if r.ContentLength > int64(max) {
		return nil, ErrDeclared
	}
	rc := http.NewResponseController(w)
	// A client that asks whether to go on (100-continue) is told so as its body
	// is first read, which is a write.
	_ = rc.SetWriteDeadline(by)
	settled, _ := until(ctx, rc.SetReadDeadline, by)
	defer settled()
	// Made as large as the body says it is, so that no growth copies it; one that
	// declares no length says -1.
	in := bytes.NewBuffer(make([]byte, 0, r.ContentLength+1+bytes.MinRead))
	if _, err := in.ReadFrom(io.LimitReader(r.Body, int64(max)+1)); err != nil {
		return nil, err
	}
	if in.Len() > max {
		return nil, ErrOver
	}
	return in.Bytes(), nil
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
