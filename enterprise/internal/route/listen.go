// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"context"
	"crypto/tls"
	"net"
	"net/http"
	"net/netip"
	"sync"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

const (
	// mostConnections is how many connections the listener has at once, whoever
	// they are from. The rest wait to be accepted.
	mostConnections = 8_192
	// mostOfAClient is how many of them may be one client's, whichever homes
	// they are for, but for its WebSockets (socketsOf).
	mostOfAClient = 512
)

// socketsOf is how many of so many connections may be WebSockets, which stay
// for as long as somebody has a home before them, and ofAClient how many of those
// may be one client's, whichever homes they are of. The rest is for requests.
func socketsOf(most int) (all, ofAClient int) {
	all = most * 5 / 8
	return all, all / 4
}

// bounded is a listener that has so many connections at once and no more.
type bounded struct {
	net.Listener
	// room has a place for each connection there is.
	room chan struct{}
	// sockets has a place for each that is a WebSocket, and openers counts those by
	// whose they are.
	sockets chan struct{}
	openers *homes.Clients
	// clients counts them by whose they are. direct is whether that is whoever
	// connected, for as long as they are connected. Else all come from a proxy,
	// and each is whoever's request it has, for as long as it has it.
	clients *homes.Clients
	direct  bool
	// closed is closed with the listener.
	closed chan struct{}
	close  func() error
}

func bounds(listener net.Listener, most, ofAClient int, direct bool) *bounded {
	sockets, each := socketsOf(most)
	b := &bounded{
		Listener: listener, room: make(chan struct{}, most), sockets: make(chan struct{}, sockets), openers: homes.NewClients(each),
		clients: homes.NewClients(ofAClient), direct: direct, closed: make(chan struct{}),
	}
	b.close = sync.OnceValue(func() error {
		close(b.closed)
		return listener.Close()
	})
	return b
}

func (b *bounded) Close() error { return b.close() }

// Accept closes a connection of a client that has as many as it may, before a
// byte of it is read: whoever comes after it does not wait for it.
func (b *bounded) Accept() (net.Conn, error) {
	select {
	case b.room <- struct{}{}:
	case <-b.closed:
		return nil, net.ErrClosed
	}
	for {
		conn, err := b.Listener.Accept()
		if err != nil {
			<-b.room
			return nil, err
		}
		s := &seat{Conn: conn, of: b}
		if !b.direct || s.takes(address(conn.RemoteAddr().String())) {
			return s, nil
		}
		_ = conn.Close()
	}
}

// seat is a connection that has a place until it is closed, and may be counted
// for a client meanwhile.
type seat struct {
	net.Conn
	of *bounded

	mu     sync.Mutex
	closed bool
	// taken is whether it is counted among what its client asks, and socket among
	// the WebSockets, of which it is one then. client is whose it is, or was last.
	taken, socket bool
	client        netip.Addr
}

// takes is whether the connection is counted, for the client if it was for
// nobody.
func (s *seat) takes(client netip.Addr) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.taken || s.closed {
		return true
	}
	s.taken, s.client = s.of.clients.Takes(client), client
	return s.taken
}

// upgrade has the connection be a WebSocket of its client's and no request, if
// there is a place for one more.
func (s *seat) upgrade() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return true
	}
	if !s.of.openers.Takes(s.client) {
		return false
	}
	select {
	case s.of.sockets <- struct{}{}:
		s.leaves()
		s.socket = true
		return true
	default:
		s.of.openers.Leaves(s.client)
		return false
	}
}

// leaves has it be counted for nobody. It is called with mu.
func (s *seat) leaves() {
	if s.taken {
		s.taken = false
		s.of.clients.Leaves(s.client)
	}
	if s.socket {
		s.socket = false
		s.of.openers.Leaves(s.client)
		<-s.of.sockets
	}
}

func (s *seat) Close() error {
	err := s.Conn.Close()
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.closed {
		s.closed = true
		s.leaves()
		<-s.of.room
	}
	return err
}

func (s *seat) CloseWrite() error { return closeWrite(s.Conn) }

type seatKey struct{}

func seatOf(ctx context.Context) *seat { return ctx.Value(seatKey{}).(*seat) }

// seated has every request of a connection find its seat.
func seated(ctx context.Context, conn net.Conn) context.Context {
	return context.WithValue(ctx, seatKey{}, under(conn))
}

// turned has a connection be nobody's any more once a request of a proxy's is
// over, with all that was left of it. One that was to be a WebSocket and waits
// for a request is none.
func turned(conn net.Conn, state http.ConnState) {
	s := under(conn)
	if state != http.StateIdle {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.of.direct || s.socket {
		s.leaves()
	}
}

// under is the seat that a connection of the server's is, by TLS or not.
func under(conn net.Conn) *seat {
	if over, is := conn.(*tls.Conn); is {
		conn = over.NetConn()
	}
	return conn.(*seat)
}
