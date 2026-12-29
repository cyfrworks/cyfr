// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package main

import (
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/vm"
)

// halfCloser is a connection whose writing side ends apart from its reading.
type halfCloser interface {
	io.ReadWriteCloser
	CloseWrite() error
}

// stream carries one of the host's connections and what it is joined to here,
// byte for byte both ways, until both directions end, ending each writer when
// its reader does. The host's connection is ended both ways then: the spawn's
// relay, or the keeper, that closed its own takes no more input, and
// Firecracker keeps the host's side open when the guest ends its writing alone.
//
// While the machine is saved and resumed (vm.RestPort) the host's connection
// ends and is not the stream's end: once it stands (stand), the stream waits
// for the one the host makes in its place (again), and goes on with it from the
// byte it was at. What it carries is counted, so the host knows, before the
// machine is saved, that nothing of it is on its way.
type stream struct {
	token string
	local io.ReadWriteCloser

	mu   sync.Mutex
	turn *sync.Cond
	host io.ReadWriteCloser
	// in and out are what was read of the host's connection and written to
	// it, since it was made.
	in, out uint64
	// held says nothing is written to the host, and writing that a write is
	// under way; standing that the host's connection may end, and fresh that
	// another was made since.
	held, writing, standing, fresh bool
	ended                          bool
	// over says the host ended it while it stood: nothing more is carried.
	over bool
}

func newStream(token string, host, local io.ReadWriteCloser) *stream {
	s := &stream{token: token, host: host, local: local}
	s.turn = sync.NewCond(&s.mu)
	return s
}

// carry carries both ways until both have ended, and closes both ends.
func (s *stream) carry() {
	var both sync.WaitGroup
	both.Add(2)
	go func() {
		defer both.Done()
		s.receive()
		if c, ok := s.local.(halfCloser); ok {
			_ = c.CloseWrite()
		} else {
			_ = s.local.Close()
		}
	}()
	go func() {
		defer both.Done()
		s.send()
		s.mu.Lock()
		s.ended = true
		s.turn.Broadcast()
		host := s.host
		s.mu.Unlock()
		// Closed only once both copies are done with its descriptor.
		if c, ok := host.(*vsockConn); ok {
			_ = unix.Shutdown(c.fd, unix.SHUT_RDWR)
		} else {
			_ = host.Close()
		}
	}()
	both.Wait()
	_ = s.host.Close()
	_ = s.local.Close()
}

// receive carries what the host sends.
func (s *stream) receive() {
	buf := make([]byte, 32<<10)
	s.mu.Lock()
	host := s.host
	s.mu.Unlock()
	for {
		n, err := host.Read(buf)
		if n > 0 {
			s.mu.Lock()
			s.in += uint64(n)
			s.mu.Unlock()
			if _, werr := s.local.Write(buf[:n]); werr != nil {
				return
			}
		}
		if err != nil {
			next := s.after(host)
			if next == nil {
				return
			}
			_ = host.Close()
			host = next
		}
	}
}

// after is the host's connection made in old's place, waited for while the
// stream stands; nil where old's end was the stream's.
func (s *stream) after(old io.ReadWriteCloser) io.ReadWriteCloser {
	s.mu.Lock()
	defer s.mu.Unlock()
	for s.host == old && s.standing && !s.ended && !s.over {
		s.turn.Wait()
	}
	if s.host == old {
		return nil
	}
	return s.host
}

// send carries what the stream's own end sends.
func (s *stream) send() {
	buf := make([]byte, 32<<10)
	for {
		n, err := s.local.Read(buf)
		if n > 0 && s.write(buf[:n]) != nil {
			return
		}
		if err != nil {
			return
		}
	}
}

// write writes b to the host, once nothing holds it: a part of it to one
// connection and the rest to the next, where one was made in its place.
func (s *stream) write(b []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	for len(b) > 0 {
		for s.held && !s.over {
			s.turn.Wait()
		}
		if s.over {
			return net.ErrClosed
		}
		host := s.host
		s.writing = true
		s.mu.Unlock()
		n, err := host.Write(b)
		s.mu.Lock()
		s.writing = false
		s.turn.Broadcast()
		if s.host == host {
			s.out += uint64(n)
		}
		b = b[n:]
		if err != nil && s.host == host {
			return err
		}
	}
	return nil
}

// hold has nothing more written to the host, once a write under way has ended,
// waited for until deadline: a host that takes nothing holds one up.
func (s *stream) hold(deadline time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.held = true
	timer := time.AfterFunc(time.Until(deadline), func() {
		s.mu.Lock()
		s.turn.Broadcast()
		s.mu.Unlock()
	})
	defer timer.Stop()
	for s.writing {
		if !time.Now().Before(deadline) {
			return errors.New("the host does not take what a stream sends")
		}
		s.turn.Wait()
	}
	return nil
}

// stand has the end of the host's connection be waited out.
func (s *stream) stand() {
	s.mu.Lock()
	s.standing, s.fresh = true, false
	s.mu.Unlock()
}

// again puts host, a connection made after the last one's end, in its place,
// and answers false for a stream that does not stand, or ended.
func (s *stream) again(host io.ReadWriteCloser) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.standing || s.ended || s.over {
		return false
	}
	// The last one's reader finds its end before it is closed, its
	// descriptor still its own.
	old := s.host
	if c, ok := old.(*vsockConn); ok {
		_ = unix.Shutdown(c.fd, unix.SHUT_RDWR)
	} else {
		_ = old.Close()
	}
	s.host, s.in, s.out, s.fresh = host, 0, 0, true
	s.turn.Broadcast()
	return true
}

// end ends the stream as the end of its host's connection would were it not
// standing: what it holds for the host is let go, and its own end closed.
func (s *stream) end() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.over = true
	s.turn.Broadcast()
	if c, ok := s.host.(*vsockConn); ok && !s.ended {
		_ = unix.Shutdown(c.fd, unix.SHUT_RDWR)
	}
}

// awaitAgain waits until deadline for a connection made in the last one's place,
// and answers whether there is one, or none is needed.
func (s *stream) awaitAgain(deadline time.Time) bool {
	for {
		s.mu.Lock()
		there := !s.standing || s.fresh || s.ended || s.over
		s.mu.Unlock()
		if there || !time.Now().Before(deadline) {
			return there
		}
		time.Sleep(time.Millisecond)
	}
}

// goOn has everything go on, and the end of the host's connection be the
// stream's again.
func (s *stream) goOn() {
	s.mu.Lock()
	s.held, s.standing = false, false
	s.turn.Broadcast()
	s.mu.Unlock()
}

// streams are the relay's joined connections: the control connection's, whose
// token is "", and each spawn's.
type streams struct {
	mu             sync.Mutex
	all            map[string]*stream
	held, standing bool
}

// stands says that the host's connections are to be made again.
func (ss *streams) stands() bool {
	ss.mu.Lock()
	defer ss.mu.Unlock()
	return ss.standing
}

// carry joins host and local as the stream of token until both have ended.
func (ss *streams) carry(token string, host, local io.ReadWriteCloser) {
	s := newStream(token, host, local)
	ss.mu.Lock()
	if ss.all == nil {
		ss.all = map[string]*stream{}
	}
	ss.all[token], s.held = s, ss.held
	ss.mu.Unlock()
	s.carry()
	ss.mu.Lock()
	if ss.all[token] == s {
		delete(ss.all, token)
	}
	ss.mu.Unlock()
}

// again gives host to the stream of token that stands for one.
func (ss *streams) again(token string, host io.ReadWriteCloser) bool {
	ss.mu.Lock()
	s := ss.all[token]
	ss.mu.Unlock()
	return s != nil && s.again(host)
}

func (ss *streams) each(do func(s *stream)) {
	ss.mu.Lock()
	all := make([]*stream, 0, len(ss.all))
	for _, s := range ss.all {
		all = append(all, s)
	}
	ss.mu.Unlock()
	for _, s := range all {
		do(s)
	}
}

// Bounds of what the relay waits for: a write under way, and the connections
// the host makes again.
var (
	holdWait  = 5 * time.Second
	againWait = 10 * time.Second
)

// answer does what the first process asks of the relay, the host's own words of
// it (vm.RestAsk), and answers as the guest does.
func (ss *streams) answer(q vm.RestAsk) vm.RestAnswer {
	a := vm.RestAnswer{Ask: q.Ask, ID: q.ID}
	switch q.Ask {
	case vm.AskHold:
		ss.mu.Lock()
		ss.held = true
		ss.mu.Unlock()
		deadline := time.Now().Add(holdWait)
		ss.each(func(s *stream) {
			if err := s.hold(deadline); err != nil {
				a.Refused = err.Error()
			}
		})
	case vm.AskStreams:
		ss.each(func(s *stream) {
			s.mu.Lock()
			a.Streams = append(a.Streams, vm.Stream{Token: s.token, In: s.in, Out: s.out})
			s.mu.Unlock()
		})
	case vm.AskStand:
		ss.each((*stream).stand)
		ss.mu.Lock()
		ss.standing = true
		ss.mu.Unlock()
	case vm.AskTell:
		ss.mu.Lock()
		control, over := ss.all[""], make([]*stream, 0, len(q.Over))
		for _, token := range q.Over {
			if s := ss.all[token]; s != nil && token != "" {
				over = append(over, s)
			}
		}
		ss.mu.Unlock()
		for _, s := range over {
			s.end()
		}
		if control == nil || !control.awaitAgain(time.Now().Add(againWait)) {
			a.Refused = "its control connection was not made again"
			return a
		}
		control.goOn()
	case vm.AskGo:
		if q.Again {
			if n := ss.awaitAgain(time.Now().Add(againWait)); n > 0 {
				a.Refused = fmt.Sprintf("%d of its connections were not made again", n)
				return a
			}
		}
		ss.mu.Lock()
		ss.held, ss.standing = false, false
		ss.mu.Unlock()
		ss.each((*stream).goOn)
	default:
		a.Refused = "it is not asked that"
	}
	return a
}

// awaitAgain waits until deadline for every stream that stands to have another
// connection, and answers how many have none.
func (ss *streams) awaitAgain(deadline time.Time) int {
	left := 0
	ss.each(func(s *stream) {
		if !s.awaitAgain(deadline) {
			left++
		}
	})
	return left
}
