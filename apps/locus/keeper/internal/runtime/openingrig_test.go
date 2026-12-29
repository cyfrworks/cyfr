// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"net"
	"sync"
	"testing"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
)

// openings are the openings of the tests' homes that no service welcomed, by
// their homes.
var openings = struct {
	sync.Mutex
	of map[*runtimetest.Host]*Opening
}{of: map[*runtimetest.Host]*Opening{}}

// openingOf is host's one opening as a service has it, over a stream of its
// own, for what needs no service.
func openingOf(t testing.TB, host *runtimetest.Host) *Opening {
	t.Helper()
	openings.Lock()
	defer openings.Unlock()
	if o := openings.of[host]; o != nil {
		return o
	}
	o := NewOpening(context.Background(), host.Home, host.Of(), host.Key(testService).Worker(), homekeys.SinceStart)
	openings.of[host] = o
	t.Cleanup(func() {
		o.close()
		openings.Lock()
		delete(openings.of, host)
		openings.Unlock()
	})
	reach(t, o, func(conn net.Conn) { host.Over(conn) })
	return o
}

// reach gives o a stream whose other end is home's.
func reach(t testing.TB, o *Opening, home func(net.Conn)) {
	t.Helper()
	ours, theirs := loopback(t)
	home(theirs)
	s := stream.New(ours, stream.Options{Own: locusstream.Locus, Heard: o.hears, Serve: func(*stream.Asked) {}})
	o.attach(s)
	go func() {
		_ = s.Run()
		o.detach(s)
	}()
}

// loopback is a connection's two ends.
func loopback(t testing.TB) (one, other net.Conn) {
	t.Helper()
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	one, err = net.Dial("tcp4", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	other, err = ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = one.Close()
		_ = other.Close()
	})
	return one, other
}

// answers is a home that answers every call with answer.
func answers(answer func(*stream.Asked)) func(net.Conn) {
	return func(conn net.Conn) {
		s := stream.New(conn, stream.Options{Own: locusstream.Home, Heard: func() bool { return true }, Serve: answer})
		go func() { _ = s.Run() }()
	}
}

// unreached is an opening that has no stream yet, whose home is host.
func unreached(t testing.TB, host *runtimetest.Host) *Opening {
	t.Helper()
	o := NewOpening(context.Background(), host.Home, host.Of(), host.Key(testService).Worker(), homekeys.SinceStart)
	t.Cleanup(o.close)
	return o
}
