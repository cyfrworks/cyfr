// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package toolsock

import (
	"encoding/json"
	"net"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
)

// requestWait bounds a connection's one request, and answerWrite an
// answer's write: the stub writes its request at once and reads its answer.
const (
	requestWait = 10 * time.Second
	answerWrite = 5 * time.Second
)

// closedSentence answers a call held when its session closed.
const closedSentence = "CYFR closed the session before this call was answered."

// Handler is the driver's side of its Server, each method run in the
// driver's loop as a command is.
type Handler interface {
	// Tools are the start's, which a listing is answered with.
	Tools() []brainwire.Tool
	// Listed is told that a listing reached the program.
	Listed() error
	// Called shows the holder the call `ask` of a tool with its arguments,
	// one object, as the wire's `ask` (Shown), and answers "", `use` being the
	// harness's own id of it, "" where it names none: the server
	// holds the call until Answer, one made while the program waits for its
	// next work until that work's holder answers it. A call that cannot be shown is answered
	// the sentence it returns, as an error the program's model reads.
	Called(ask, use, name string, arguments json.RawMessage) (refusal string, err error)
}

// Server is a driver's end of the socket, its space's one listener, from
// before its program starts until it is closed. Each connection's one
// request is read in a goroutine of its own and handed to the driver's loop
// (its Inbox), so everything a request changes is the loop's, as every
// method here is. A held call has no clock of the driver's.
type Server struct {
	l      *net.UnixListener
	quit   chan struct{}
	closed bool
	held   map[string]net.Conn
}

// Serve binds the socket `name` and hands each request to `h` through
// `inbox`.
func Serve(name string, inbox chan<- func() error, h Handler) (*Server, error) {
	l, err := Listen(name)
	if err != nil {
		return nil, err
	}
	s := &Server{l: l, quit: make(chan struct{}), held: map[string]net.Conn{}}
	go func() {
		for {
			conn, err := Accept(l)
			if err != nil {
				return
			}
			go func() {
				_ = conn.SetReadDeadline(time.Now().Add(requestWait))
				r, err := ReadRequest(conn)
				if err != nil {
					_ = conn.Close()
					return
				}
				select {
				case inbox <- func() error { return s.request(h, conn, r) }:
				case <-s.quit:
					_ = conn.Close()
				}
			}()
		}
	}()
	return s, nil
}

func reply(conn net.Conn, answer any) error {
	_ = conn.SetWriteDeadline(time.Now().Add(answerWrite))
	return WriteAnswer(conn, answer)
}

// request answers a listing with the start's tools, and shows a call,
// holding its connection. One handed in for a server since closed is closed
// unanswered.
func (s *Server) request(h Handler, conn net.Conn, r Request) error {
	if s.closed {
		_ = conn.Close()
		return nil
	}
	if r.Op == "list" {
		// A listing its client was not handed is no listing.
		if reply(conn, Listing{Tools: h.Tools()}) != nil {
			return nil
		}
		return h.Listed()
	}
	arguments := r.Arguments
	// MCP's arguments are optional: none is an empty object.
	if len(arguments) == 0 || string(arguments) == "null" {
		arguments = json.RawMessage(`{}`)
	}
	if !isObject(arguments) {
		_ = reply(conn, Result{Text: "CYFR takes a call's arguments as one object.", IsError: true})
		return nil
	}
	ask := brainwire.NewUUID()
	s.held[ask] = conn
	refusal, err := h.Called(ask, r.Use, r.Name, arguments)
	if refusal != "" {
		delete(s.held, ask)
		_ = reply(conn, Result{Text: refusal, IsError: true})
	}
	return err
}

// Shown is a call as the wire's `ask` on `c`, or the sentence that refuses one
// past a line.
func Shown(c *brainwire.Conn, ask, name string, arguments json.RawMessage) (*brainwire.Event, string) {
	e := brainwire.NewEvent("ask").Set("ask", ask).Set("name", name).Set("arguments", arguments)
	if !c.Carries(e) {
		return nil, "This call's arguments are past what CYFR takes in one call; make it smaller."
	}
	return e, ""
}

// Answer writes CYFR's answer to the call held as `ask`, and says whether a
// call was held under it and took the answer.
func (s *Server) Answer(ask, content string, isError bool) (held, written bool) {
	conn, ok := s.held[ask]
	if !ok {
		return false, false
	}
	delete(s.held, ask)
	return true, reply(conn, Result{Text: content, IsError: isError}) == nil
}

// Holding says whether a call waits for its answer.
func (s *Server) Holding() bool { return len(s.held) > 0 }

// Close stops accepting, answers every call still held an error and closes
// the listener: no request reaches a closed session's loop.
func (s *Server) Close(by time.Time) {
	if s.closed {
		return
	}
	s.closed = true
	close(s.quit)
	_ = s.l.Close()
	deadline := time.Now().Add(answerWrite)
	if !by.IsZero() && by.Before(deadline) {
		deadline = by
	}
	for _, conn := range s.held {
		_ = conn.SetWriteDeadline(deadline)
		_ = WriteAnswer(conn, Result{Text: closedSentence, IsError: true})
	}
}

func isObject(raw json.RawMessage) bool {
	var m map[string]json.RawMessage
	return json.Unmarshal(raw, &m) == nil && m != nil
}
