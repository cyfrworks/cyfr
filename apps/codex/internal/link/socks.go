// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package link

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The engine's route to a server it reaches through the link: a SOCKS5
// proxy on loopback, which the app's engine is told to use for that
// server's session alone, with the engine's own loopback bypass taken
// away (desktop/src/policy.js linkRoute), so that the private name, which
// the engine would otherwise resolve itself to this computer's loopback,
// is asked of the proxy by name. The proxy carries a CONNECT to that one
// host and port through the tunnel, and refuses every other request: an
// address by number, another name, another command, an authentication.

// socksWithin bounds a request's greeting and its CONNECT.
const socksWithin = 10 * time.Second

// SOCKS is a SOCKS5 proxy for one host, Host of a link, whose connections
// dial opens.
type SOCKS struct {
	ln   net.Listener
	host string
	dial func(ctx context.Context, network, addr string) (net.Conn, error)

	mu    sync.Mutex
	conns map[net.Conn]struct{}
	done  chan struct{}
}

// ServeSOCKS serves the proxy on a new listener on 127.0.0.1 at a port the
// system picks, for host alone, until Close.
func ServeSOCKS(host string, dial func(ctx context.Context, network, addr string) (net.Conn, error)) (*SOCKS, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	s := &SOCKS{ln: ln, host: strings.ToLower(host), dial: dial, conns: map[net.Conn]struct{}{}, done: make(chan struct{})}
	go s.serve()
	return s, nil
}

// Proxy is the proxy's address as the engine's proxy rule names it,
// socks5://127.0.0.1:<port>.
func (s *SOCKS) Proxy() string {
	return "socks5://127.0.0.1:" + strconv.Itoa(s.ln.Addr().(*net.TCPAddr).Port)
}

// Close stops the proxy and closes every connection it carries.
func (s *SOCKS) Close() error {
	err := s.ln.Close()
	<-s.done
	s.mu.Lock()
	for c := range s.conns {
		c.Close()
	}
	s.conns = nil
	s.mu.Unlock()
	return err
}

func (s *SOCKS) serve() {
	defer close(s.done)
	for {
		c, err := s.ln.Accept()
		if err != nil {
			return
		}
		if !s.hold(c) {
			c.Close()
			return
		}
		go s.carry(c)
	}
}

// hold keeps c among the connections Close closes, unless the proxy has
// closed.
func (s *SOCKS) hold(c net.Conn) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.conns == nil {
		return false
	}
	s.conns[c] = struct{}{}
	return true
}

func (s *SOCKS) release(c net.Conn) {
	s.mu.Lock()
	delete(s.conns, c)
	s.mu.Unlock()
	c.Close()
}

// The replies the proxy gives (RFC 1928 §6).
const (
	socksSucceeded   = 0x00
	socksNotAllowed  = 0x02
	socksUnreachable = 0x04
	socksNoCommand   = 0x07
	socksNoAddress   = 0x08
)

var errSOCKS = errors.New("not a SOCKS5 CONNECT the link carries")

// carry reads one request on c and, for a CONNECT to the proxy's host,
// joins c to a connection through the tunnel.
func (s *SOCKS) carry(c net.Conn) {
	defer s.release(c)
	c.SetDeadline(time.Now().Add(socksWithin))
	ctx, cancel := context.WithTimeout(context.Background(), socksWithin)
	defer cancel()
	up, err := s.connect(ctx, c)
	if err != nil {
		return
	}
	defer up.Close()
	c.SetDeadline(time.Time{})
	done := make(chan struct{}, 2)
	go func() { io.Copy(up, c); closeWrite(up); done <- struct{}{} }()
	go func() { io.Copy(c, up); closeWrite(c); done <- struct{}{} }()
	<-done
	<-done
}

func closeWrite(c net.Conn) {
	if w, ok := c.(interface{ CloseWrite() error }); ok {
		w.CloseWrite()
		return
	}
	c.Close()
}

// connect reads the greeting, which must offer no authentication, and a
// CONNECT by name to the proxy's host, and answers it.
func (s *SOCKS) connect(ctx context.Context, c net.Conn) (net.Conn, error) {
	var head [2]byte
	if _, err := io.ReadFull(c, head[:]); err != nil || head[0] != 5 || head[1] == 0 {
		return nil, errSOCKS
	}
	methods := make([]byte, head[1])
	if _, err := io.ReadFull(c, methods); err != nil {
		return nil, errSOCKS
	}
	if !strings.ContainsRune(string(methods), 0) {
		c.Write([]byte{5, 0xff})
		return nil, errSOCKS
	}
	if _, err := c.Write([]byte{5, 0}); err != nil {
		return nil, err
	}
	var req [4]byte
	if _, err := io.ReadFull(c, req[:]); err != nil || req[0] != 5 {
		return nil, errSOCKS
	}
	if req[1] != 1 {
		reply(c, socksNoCommand)
		return nil, errSOCKS
	}
	if req[3] != 3 {
		reply(c, socksNoAddress)
		return nil, errSOCKS
	}
	var n [1]byte
	if _, err := io.ReadFull(c, n[:]); err != nil {
		return nil, errSOCKS
	}
	name := make([]byte, int(n[0])+2)
	if _, err := io.ReadFull(c, name); err != nil {
		return nil, errSOCKS
	}
	port := binary.BigEndian.Uint16(name[len(name)-2:])
	addr := net.JoinHostPort(strings.ToLower(string(name[:len(name)-2])), strconv.Itoa(int(port)))
	if addr != s.host {
		reply(c, socksNotAllowed)
		return nil, errSOCKS
	}
	up, err := s.dial(ctx, "tcp", addr)
	if err != nil {
		reply(c, socksUnreachable)
		return nil, err
	}
	if err := reply(c, socksSucceeded); err != nil {
		up.Close()
		return nil, err
	}
	return up, nil
}

// reply answers a request with code, naming no bound address.
func reply(c net.Conn, code byte) error {
	_, err := c.Write([]byte{5, code, 0, 1, 0, 0, 0, 0, 0, 0})
	return err
}
