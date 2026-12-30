// SPDX-License-Identifier: FSL-1.1-Apache-2.0
// Copyright 2026 CYFR Works Inc.

package route

import (
	"net"
	"sync"

	"github.com/cyfrworks/cyfr/enterprise/internal/homes"
)

// mostConnections is how many connections the listener has at once, whoever
// they are from. The rest wait to be accepted.
const mostConnections = 8_192

// bounded is a listener that has so many connections at once and no more.
type bounded struct {
	net.Listener
	// room has a place for each connection there is.
	room chan struct{}
	// clients counts them by who connected, where that is the client. It is nil
	// where all come from a proxy, whose clients are counted as they enter.
	clients *homes.Clients
	// closed is closed with the listener.
	closed chan struct{}
	close  func() error
}

func bounds(listener net.Listener, most int, clients *homes.Clients) *bounded {
	b := &bounded{Listener: listener, room: make(chan struct{}, most), clients: clients, closed: make(chan struct{})}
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
		if b.clients == nil {
			return &placed{Conn: conn, leave: sync.OnceFunc(func() { <-b.room })}, nil
		}
		if client := address(conn.RemoteAddr().String()); b.clients.Takes(client) {
			return &placed{Conn: conn, leave: sync.OnceFunc(func() {
				b.clients.Leaves(client)
				<-b.room
			})}, nil
		}
		_ = conn.Close()
	}
}

// placed is a connection that has a place until it is closed.
type placed struct {
	net.Conn
	leave func()
}

func (p *placed) Close() error {
	defer p.leave()
	return p.Conn.Close()
}

func (p *placed) CloseWrite() error { return closeWrite(p.Conn) }
