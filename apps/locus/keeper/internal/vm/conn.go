// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package vm

import (
	"errors"
	"net"
	"sync"
	"time"
)

// ErrHeld is a write not made because its connection is held.
var ErrHeld = errors.New("vm: the machine is at rest, and nothing is sent to it")

// Conn is the host's end of one of a guest's connections, which outlives the
// connection it is made over: while the machine is saved and resumed that one
// ends, another is given in its place (Again), and what is read and written goes
// on from the byte it was at. Both sides count what they read and wrote since
// the connection was made, so that nothing is on its way while there is none.
type Conn struct {
	// Within, where set, bounds each write. Waits, where set, is what a write
	// waits by where the connection is held, work having come to a machine at
	// rest: it answers once the connection is held no more, or false where it
	// is to stay so, and the write is refused (ErrHeld). Neither changes once
	// the connection is in use.
	Within time.Duration
	Waits  func() bool

	mu   sync.Mutex
	turn *sync.Cond
	conn net.Conn
	// in and out are the bytes read and written since conn was made.
	in, out uint64
	// held says nothing is written, writing that a write is under way, and
	// standing that conn's end is not this one's.
	held, writing, standing, closed bool
}

// NewConn is conn, held to nothing yet.
func NewConn(conn net.Conn) *Conn {
	c := &Conn{conn: conn}
	c.turn = sync.NewCond(&c.mu)
	return c
}

// Read reads what the guest sends, over one connection after another.
func (c *Conn) Read(b []byte) (int, error) {
	c.mu.Lock()
	conn := c.conn
	c.mu.Unlock()
	for {
		n, err := conn.Read(b)
		c.mu.Lock()
		if n > 0 {
			c.in += uint64(n)
			c.mu.Unlock()
			return n, nil
		}
		for err != nil && c.conn == conn && c.standing && !c.closed {
			c.turn.Wait()
		}
		next := c.conn
		c.mu.Unlock()
		if err == nil || next == conn {
			return n, err
		}
		conn = next
	}
}

// Write writes b, once nothing holds the connection: whole over one connection,
// or an error.
func (c *Conn) Write(b []byte) (int, error) { return c.write(b, true) }

// Offer writes b, or answers ErrHeld where the connection is held.
func (c *Conn) Offer(b []byte) error {
	_, err := c.write(b, false)
	return err
}

// Await waits as a write does until nothing holds the connection, and answers
// ErrHeld where it is to stay held. It may be held again by the time it answers.
func (c *Conn) Await() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.await()
}

// await is Await with c.mu held, which it lets go while it waits.
func (c *Conn) await() error {
	for c.held && !c.closed {
		if c.Waits == nil {
			c.turn.Wait()
			continue
		}
		c.mu.Unlock()
		goes := c.Waits()
		c.mu.Lock()
		if !goes {
			return ErrHeld
		}
	}
	if c.closed {
		return net.ErrClosed
	}
	return nil
}

func (c *Conn) write(b []byte, wait bool) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	switch {
	case wait:
		if err := c.await(); err != nil {
			return 0, err
		}
	case c.closed:
		return 0, net.ErrClosed
	case c.held:
		return 0, ErrHeld
	}
	conn := c.conn
	c.writing = true
	c.mu.Unlock()
	if c.Within > 0 {
		_ = conn.SetWriteDeadline(time.Now().Add(c.Within))
	}
	n, err := conn.Write(b)
	c.mu.Lock()
	c.writing = false
	c.out += uint64(n)
	c.turn.Broadcast()
	return n, err
}

// Close ends it, whichever connection it is over.
func (c *Conn) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.closed = true
	c.turn.Broadcast()
	return c.conn.Close()
}

// SetReadDeadline bounds the reads of the connection it is over now.
func (c *Conn) SetReadDeadline(t time.Time) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.conn.SetReadDeadline(t)
}

// Closed says that it was closed.
func (c *Conn) Closed() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.closed
}

// Hold has nothing more written, once a write under way has ended, waited for
// until deadline: a guest that takes nothing holds one up.
func (c *Conn) Hold(deadline time.Time) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.held = true
	timer := time.AfterFunc(time.Until(deadline), func() {
		c.mu.Lock()
		c.turn.Broadcast()
		c.mu.Unlock()
	})
	defer timer.Stop()
	for c.writing {
		if !time.Now().Before(deadline) {
			return errors.New("vm: the guest does not take what is sent to it")
		}
		c.turn.Wait()
	}
	return nil
}

// Carried are the bytes read and written since its connection was made.
func (c *Conn) Carried() (in, out uint64) {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.in, c.out
}

// Stand has the end of the connection it is over be waited out.
func (c *Conn) Stand() {
	c.mu.Lock()
	c.standing = true
	c.mu.Unlock()
}

// Again goes on over conn, or answers false for one closed meanwhile, and conn
// stays its caller's.
func (c *Conn) Again(conn net.Conn) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return false
	}
	_ = c.conn.Close()
	_ = conn.SetDeadline(time.Time{})
	c.conn, c.in, c.out = conn, 0, 0
	c.turn.Broadcast()
	return true
}

// GoOn has it written to again, and the end of its connection be its own.
func (c *Conn) GoOn() {
	c.mu.Lock()
	c.held, c.standing = false, false
	c.turn.Broadcast()
	c.mu.Unlock()
}

// past leaves n bytes of what was read out of what it carried: the greeting of
// the guest's relay, which is none of the guest's keeper's.
func (c *Conn) past(n int) {
	c.mu.Lock()
	c.in -= uint64(n)
	c.mu.Unlock()
}

// take is the connection it is over, whose it is no more.
func (c *Conn) take() net.Conn {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.conn
}
