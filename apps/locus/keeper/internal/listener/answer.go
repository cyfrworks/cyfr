// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package listener

import (
	"context"
	"errors"
	"net"
	"net/http"
	"os"
	"strconv"
	"sync/atomic"
	"time"
)

// Answer writes a whole answer of body, its length declared, within
// AnswerTimeout of its start and no longer than ctx lasts. What is held for the
// answer is its holder's to give back once this returns, whether its client took
// it or, for the reason answered, did not: the connection is gone then.
func Answer(ctx context.Context, w http.ResponseWriter, status int, contentType string, body []byte) error {
	return Writing(ctx, w, time.Now().Add(AnswerTimeout), func() error {
		h := w.Header()
		h.Set("Content-Type", contentType)
		h.Set("Content-Length", strconv.Itoa(len(body)))
		w.WriteHeader(status)
		_, err := w.Write(body)
		return err
	})
}

// Writing runs write, which writes to w, and sends what it wrote, by the instant
// by and no longer than ctx lasts: what is under way ends then, for the reason
// answered, and nothing is written once ctx is over. The connection of one that
// was not taken is gone when this returns, with all it had to send (conn).
func Writing(ctx context.Context, w http.ResponseWriter, by time.Time, write func() error) error {
	rc := http.NewResponseController(w)
	settled, err := until(ctx, rc.SetWriteDeadline, by)
	if err == nil {
		err = ctx.Err()
	}
	if err == nil {
		err = write()
	}
	if err == nil {
		err = rc.Flush()
	}
	settled()
	if err == nil {
		// What net/http itself still writes of the answer, its last chunk, has the
		// rest of its time.
		_ = rc.SetWriteDeadline(by)
		return nil
	}
	if conn, _, taken := rc.Hijack(); taken == nil {
		_ = conn.Close()
	}
	return err
}

// past is an instant long gone, which a deadline is set to where what is under
// way must end.
var past = time.Unix(1, 0)

// until has set, the deadline of a connection's reads or of its writes, end what
// is under way there at the instant by, and at once when ctx is over. Once
// settled has returned neither touches the connection any more, which has no
// deadline then but where they came first.
func until(ctx context.Context, set func(time.Time) error, by time.Time) (settled func(), err error) {
	if err := set(time.Time{}); err != nil {
		return func() {}, err
	}
	ctx, cancel := context.WithDeadline(ctx, by)
	done := make(chan struct{})
	stop := context.AfterFunc(ctx, func() {
		defer close(done)
		_ = set(past)
	})
	return func() {
		if !stop() {
			<-done
		}
		cancel()
	}, nil
}

// conn is a role's connection. One whose writes are cut short is reset as it is
// closed: closed as any other it would leave the kernel with what it still had to
// send, up to its whole send queue, for as long as its client reads nothing. A
// client that has read nothing for so long may hear of it only as it next writes.
//
// Nothing is written on it after a write that was cut short: what follows half of
// one is nothing its client can read, and TLS, which says that it closes, would
// wait for that client to take it.
type conn struct {
	*net.TCPConn
	isCut atomic.Bool
}

func (c *conn) Write(b []byte) (int, error) {
	if c.isCut.Load() {
		return 0, os.ErrDeadlineExceeded
	}
	n, err := c.TCPConn.Write(b)
	if errors.Is(err, os.ErrDeadlineExceeded) {
		c.isCut.Store(true)
	}
	return n, err
}

func (c *conn) SetWriteDeadline(at time.Time) error {
	if at.Equal(past) {
		_ = c.SetLinger(0)
	}
	return c.TCPConn.SetWriteDeadline(at)
}

// Accepting is ln, whose connections are each ended so where what is written on
// one is cut short (conn).
func Accepting(ln net.Listener) net.Listener { return accepting{ln} }

// accepting is a listener whose connections are each a conn.
type accepting struct{ net.Listener }

func (l accepting) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if tcp, is := c.(*net.TCPConn); is {
		return &conn{TCPConn: tcp}, nil
	}
	return c, err
}
