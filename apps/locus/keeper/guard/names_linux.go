// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package guard

import (
	"encoding/binary"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

// A routed space's names. Its two sockets are bound at 127.0.0.11:53 in
// its own namespace, where its resolver configuration points, so its
// queries never leave it: the guard reads them there and writes each answer
// back. The names of a route held to its hosts it answers itself (known.go);
// those of any other it asks the island's resolver, Docker's, in the guard's
// own namespace. A space that has no such sockets, a runner, has no resolver
// at all.

const (
	// islandResolver is Docker's resolver in the guard's namespace.
	islandResolver = "127.0.0.11:53"
	// maxQueries bounds the UDP queries of one route being answered at
	// once; a query past it is dropped, as a busy resolver's would be.
	maxQueries = 32
	// maxStreams bounds one route's TCP connections at once.
	maxStreams = 4
	// queryTimeout bounds the island's resolver's answer to one query, and
	// streamTimeout one TCP connection's whole exchange.
	queryTimeout  = 5 * time.Second
	streamTimeout = 15 * time.Second
)

// names answers one route's queries until stopped.
type names struct {
	udp      net.PacketConn
	tcp      net.Listener
	upstream string
	known    atomic.Pointer[known]
	// unreached takes each name a query asks for that its space does not
	// reach, before it is answered.
	unreached func(name, reason string)
	wg        sync.WaitGroup
	once      sync.Once
	// open holds every connection being answered, which stop closes.
	mu     sync.Mutex
	open   map[io.Closer]bool
	closed bool
	// answered counts the queries answered, and refused those of them for a
	// name its space does not reach, which the route's withdrawal logs: how
	// many, never which.
	answered, refused atomic.Uint64
}

// hold records c as being answered, or closes it where stop came first.
func (n *names) hold(c io.Closer) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.closed {
		_ = c.Close()
		return false
	}
	n.open[c] = true
	return true
}

func (n *names) release(c io.Closer) {
	n.mu.Lock()
	delete(n.open, c)
	n.mu.Unlock()
	_ = c.Close()
}

// serveNames starts answering the queries a space sends to its sockets from
// what its route knows, asking upstream where that is every name, and tells
// unreached each name it refuses. Each socket is the guard's to close.
func serveNames(udp, tcp *os.File, knows known, upstream string, unreached func(name, reason string)) (*names, error) {
	pc, err := net.FilePacketConn(udp)
	if err != nil {
		return nil, err
	}
	ln, err := net.FileListener(tcp)
	if err != nil {
		pc.Close()
		return nil, err
	}
	n := &names{udp: pc, tcp: ln, upstream: upstream, unreached: unreached, open: map[io.Closer]bool{}}
	n.know(knows)
	n.wg.Add(2)
	go n.datagrams()
	go n.streams()
	return n, nil
}

// know makes knows what every query from here on is answered from.
func (n *names) know(knows known) { n.known.Store(&knows) }

// stop closes the route's sockets and waits for every query being answered.
func (n *names) stop() {
	n.once.Do(func() {
		_ = n.udp.Close()
		_ = n.tcp.Close()
		n.mu.Lock()
		n.closed = true
		for c := range n.open {
			_ = c.Close()
		}
		n.mu.Unlock()
	})
	n.wg.Wait()
}

func (n *names) datagrams() {
	defer n.wg.Done()
	busy := make(chan struct{}, maxQueries)
	for {
		buf := make([]byte, maxQueryBytes)
		size, from, err := n.udp.ReadFrom(buf)
		if err != nil {
			return
		}
		if !placed(busy) {
			continue
		}
		n.wg.Add(1)
		go func(query []byte) {
			defer n.wg.Done()
			defer func() { <-busy }()
			answer, refused := n.answer("udp", query, time.Now().Add(queryTimeout))
			if answer == nil {
				return
			}
			if _, err := n.udp.WriteTo(answer, from); err == nil {
				n.count(refused)
			}
		}(buf[:size])
	}
}

func (n *names) streams() {
	defer n.wg.Done()
	busy := make(chan struct{}, maxStreams)
	for {
		c, err := n.tcp.Accept()
		if err != nil {
			return
		}
		if !placed(busy) {
			c.Close()
			continue
		}
		n.wg.Add(1)
		go func() {
			defer n.wg.Done()
			defer func() { <-busy }()
			if !n.hold(c) {
				return
			}
			defer n.release(c)
			n.stream(c, time.Now().Add(streamTimeout))
		}()
	}
}

// stream answers the queries c sends, one after another, until it ends, one
// has no answer or by has passed.
func (n *names) stream(c net.Conn, by time.Time) {
	_ = c.SetDeadline(by)
	for {
		query, err := readMessage(c, maxQueryBytes)
		if err != nil {
			return
		}
		answer, refused := n.answer("tcp", query, by)
		if answer == nil || writeMessage(c, answer) != nil {
			return
		}
		n.count(refused)
	}
}

// answer is the answer to query, which came over network, and whether it
// refuses a name its space does not reach; nil where there is none by by.
func (n *names) answer(network string, query []byte, by time.Time) ([]byte, bool) {
	knows := n.known.Load()
	if !knows.every {
		answer, refused := knows.answer(query, network == "tcp")
		if refused.name != "" {
			n.unreached(refused.name, refused.reason)
		}
		return answer, refused.name != ""
	}
	up, err := net.DialTimeout(network, n.upstream, queryTimeout)
	if err != nil || !n.hold(up) {
		return nil, false
	}
	defer n.release(up)
	_ = up.SetDeadline(by)
	if network == "tcp" {
		if writeMessage(up, query) != nil {
			return nil, false
		}
		answer, err := readMessage(up, math.MaxUint16)
		if err != nil {
			return nil, false
		}
		return answer, false
	}
	if _, err := up.Write(query); err != nil {
		return nil, false
	}
	answer := make([]byte, maxQueryBytes)
	size, err := up.Read(answer)
	if err != nil {
		return nil, false
	}
	return answer[:size], false
}

func (n *names) count(refused bool) {
	n.answered.Add(1)
	if refused {
		n.refused.Add(1)
	}
}

// readMessage reads one DNS message of a stream, its length before it
// (RFC 1035 §4.2.2), refusing one longer than most.
func readMessage(r io.Reader, most int) ([]byte, error) {
	var length [2]byte
	if _, err := io.ReadFull(r, length[:]); err != nil {
		return nil, err
	}
	size := int(binary.BigEndian.Uint16(length[:]))
	if size > most {
		return nil, fmt.Errorf("a message of %d bytes, more than %d", size, most)
	}
	message := make([]byte, size)
	_, err := io.ReadFull(r, message)
	return message, err
}

func writeMessage(w io.Writer, message []byte) error {
	_, err := w.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(message))), message...))
	return err
}
