// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"errors"
	"io"
	"net"
	"net/http"
	"strconv"
	"testing"
	"time"

	"crypto/tls"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/network"
)

// record is one of n bytes, as TLS has it.
func record(n int) []byte { return append([]byte{22, 3, 3, byte(n >> 8), byte(n)}, make([]byte, n)...) }

// What a server says is handed on a record at a time, however long a read asks for. One
// that says more than maxHandshake in its handshake, or after it more than maxBetween with
// none of its answer among it, is read no further, while any amount goes on that has.
func TestAServerSaysNoMoreForTLSAloneThanIsKept(t *testing.T) {
	buf := make([]byte, 64<<10)
	reads := func(through bool, sizes ...int) (read []int) {
		var all []byte
		for _, n := range sizes {
			all = append(all, record(n)...)
		}
		r := &records{from: bytes.NewReader(all), through: through}
		for {
			n, err := r.Read(buf)
			if err != nil {
				if !errors.Is(err, errLongOwn) {
					t.Fatalf("after %v: %v", read, err)
				}
				return read
			}
			read = append(read, n)
		}
	}
	equal(t, "what was read of a handshake", reads(false, 100, 8_000, 1, 8_000, 283, 1), []int{5, 100, 5, 8_000, 5, 1, 5, 8_000, 5, 283})
	equal(t, "what was read after it", reads(true, 2_000, 2_096, 1, 1), []int{5, 2_000, 5, 2_096, 5, 1})
	r := &records{from: bytes.NewReader(bytes.Repeat(record(16_000), 50)), through: true}
	total := 0
	for total < 50*16_005 {
		n, err := r.Read(buf)
		if err != nil {
			t.Fatalf("after %d bytes: %v", total, err)
		}
		total += n
		r.own = 0 // as secured has it, once some of an answer came
	}
}

// A home's servers that begin a handshake and stop hold up no other home's, however many
// its runs ask, and each ends in its time; and what stood still gives way to the home's own
// others.
func TestServersThatStopInAHandshakeHoldUpNoOtherHome(t *testing.T) {
	pair, trusted := trustedLeaf(t)
	if !trusted {
		return
	}
	stops, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stops.Close() })
	go func() {
		for {
			conn, err := stops.Accept()
			if err != nil {
				return
			}
			t.Cleanup(func() { _ = conn.Close() })
			_, _ = conn.Write([]byte{22, 3, 3, 0, 100, 2, 0, 0, 96}) // some of its first word, and no more
		}
	}()
	good := serveRaw(t, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok", &tls.Config{Certificates: []tls.Certificate{pair}, NextProtos: []string{"http/1.1"}})
	asks := func(r *relayRig, url string) uint64 { return r.fetch(r.pin(url, "fetch", ""), "GET", "/", nil, nil) }
	url := "https://api.test:" + strconv.Itoa(stops.Addr().(*net.TCPAddr).Port) + "/"
	host := runtimetest.Start(t)
	var rigs []*relayRig
	var all []uint64
	began := time.Now()
	for range 2 {
		r := fetchRigOn(t, host)
		for range runnerwire.ConnectionPlaces / runnerwire.SecuredPlaces {
			rigs, all = append(rigs, r), append(all, asks(r, url))
		}
	}
	for until := time.Now().Add(20 * time.Second); service.handshakes.count.Held() < handshakesShare; time.Sleep(time.Millisecond) { // sleep-ok: polled
		if time.Now().After(until) {
			t.Fatal("the home's share was not taken")
		}
	}
	for range 5 {
		other, at := newFetchRig(t), time.Now()
		if got := other.read(asks(other, good.url("https", "/")), true); got.end != "" || time.Since(at) > handshakeStands/2 {
			t.Fatalf("another home's fetch ended %q after %v", got.end, time.Since(at))
		}
		if held := service.handshakes.count.Held(); held > handshakesShare+handshakeHolds {
			t.Fatalf("one home's handshakes have %d bytes", held)
		}
	}
	for i, re := range all {
		if got := rigs[i].read(re, true); got.end != "connect_timeout" {
			t.Fatalf("a server that stopped ended %q", got.end)
		}
	}
	if took, late := time.Since(began), 3*time.Duration(network.ConnectTimeoutMs)*time.Millisecond; took > late {
		t.Fatalf("they were over after %v", took)
	}
	if held := service.handshakes.count.Held(); held != 0 {
		t.Fatalf("%d bytes are held of handshakes that are over", held)
	}
}

// A runner has six fetches over https open at once, and what is past that waits until one
// of them is over; its attached fetches wait for none of it. Over http it has fourteen.
func TestARunnersConnectionsHaveItsPlaces(t *testing.T) {
	pair, trusted := trustedLeaf(t)
	if !trusted {
		return
	}
	came, ends := make(chan string, 64), make(chan struct{})
	serve := func(over *tls.Config) string {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		srv := &http.Server{ReadHeaderTimeout: 10 * time.Second, TLSConfig: over, Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
			came <- req.URL.Path
			<-ends
			_, _ = io.WriteString(w, "ok")
		})}
		t.Cleanup(func() { _ = srv.Close() })
		if over != nil {
			go func() { _ = srv.ServeTLS(ln, "", "") }()
		} else {
			go func() { _ = srv.Serve(ln) }()
		}
		return "://api.test:" + strconv.Itoa(ln.Addr().(*net.TCPAddr).Port) + "/x"
	}
	open := func(within time.Duration) (n int) {
		for {
			select {
			case <-came:
				n++
			case <-time.After(within):
				return n
			}
		}
	}
	secure := "https" + serve(&tls.Config{Certificates: []tls.Certificate{pair}, NextProtos: []string{"http/1.1"}})
	plain := "http" + serve(nil)
	r := newFetchRig(t)
	var all []uint64
	for range 8 {
		all = append(all, r.fetch(r.pin(secure, "fetch", ""), "GET", "/x", nil, nil))
	}
	if n := open(time.Second); n != runnerwire.ConnectionPlaces/runnerwire.SecuredPlaces {
		t.Fatalf("%d fetches over https are open at once", n)
	}
	r.host.Answer("attached_fetch", runtimetest.Frames([]byte("hsealed-head"), []byte("esealed-end")))
	if got := r.read(r.attached("call_beside", "GET", "https://api.test/x", nil, nil), true); got.end != "" || len(got.frames) != 2 {
		t.Fatalf("an attached fetch beside them ended %q with %d frames", got.end, len(got.frames))
	}
	ends <- struct{}{}
	if n := open(time.Second); n != 1 {
		t.Fatalf("%d more are open once one is over", n)
	}
	other := newFetchRig(t)
	for range runnerwire.MaxFetches {
		other.fetch(other.pin(plain, "fetch", ""), "GET", "/x", nil, nil)
	}
	if n := open(time.Second); n != runnerwire.ConnectionPlaces/runnerwire.PlainPlaces {
		t.Fatalf("%d fetches over http are open at once", n)
	}
	close(ends)
	for _, re := range all {
		if got := r.read(re, true); got.end != "" || string(got.body) != "ok" {
			t.Fatalf("one of them ended %q with %q", got.end, got.body)
		}
	}
}

// written is a connection each of whose writes, but the first, comes after a while.
type written struct {
	net.Conn
	after time.Duration
	n     int
}

func (w *written) Write(p []byte) (int, error) {
	if w.n++; w.n > 1 && w.n < 4 {
		time.Sleep(w.after) // sleep-ok: a server that is slow
	}
	return w.Conn.Write(p)
}

type slowly struct {
	net.Listener
	after time.Duration
}

func (s slowly) Accept() (net.Conn, error) {
	conn, err := s.Listener.Accept()
	if err != nil {
		return nil, err
	}
	return &written{Conn: conn, after: s.after}, nil
}

// A server that takes over a second between its two flights is waited for, though more of
// its home's are asked at once than have room.
func TestASlowHandshakeIsWaitedForWhileOthersWait(t *testing.T) {
	pair, trusted := trustedLeaf(t)
	if !trusted {
		return
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{ReadHeaderTimeout: 10 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "ok") }),
		TLSConfig: &tls.Config{Certificates: []tls.Certificate{pair}, MaxVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"}}}
	t.Cleanup(func() { _ = srv.Close() })
	go func() { _ = srv.ServeTLS(slowly{ln, 1300 * time.Millisecond}, "", "") }()
	r := newFetchRig(t)
	var all []uint64
	for range runnerwire.ConnectionPlaces / runnerwire.SecuredPlaces {
		all = append(all, r.fetch(r.pin("https://api.test:"+strconv.Itoa(ln.Addr().(*net.TCPAddr).Port)+"/", "fetch", ""), "GET", "/", nil, nil))
	}
	for _, re := range all {
		if got := r.read(re, true); got.end != "" || string(got.body) != "ok" {
			t.Fatalf("one of them ended %q with %q", got.end, got.body)
		}
	}
}

// Homes whose servers send their handshakes a byte at a time have all the room there is for
// those, and leave it to another home's in the time a handshake has.
func TestServersThatTrickleAHandshakeHoldUpAnotherHomeNoLongerThanOneMayStand(t *testing.T) {
	pair, trusted := trustedLeaf(t)
	if !trusted {
		return
	}
	trickles, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = trickles.Close() })
	go func() {
		for {
			conn, err := trickles.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				_, err := conn.Write([]byte{22, 3, 3, 1, 0, 2, 0, 0, 252})
				for err == nil {
					time.Sleep(100 * time.Millisecond) // sleep-ok: it trickles
					_, err = conn.Write([]byte{0})
				}
			}()
		}
	}()
	good := serveRaw(t, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok", &tls.Config{Certificates: []tls.Certificate{pair}, NextProtos: []string{"http/1.1"}})
	for range 4 {
		r := newFetchRig(t)
		for range runnerwire.ConnectionPlaces / runnerwire.SecuredPlaces {
			r.fetch(r.pin("https://api.test:"+strconv.Itoa(trickles.Addr().(*net.TCPAddr).Port)+"/", "fetch", ""), "GET", "/", nil, nil)
		}
	}
	for until := time.Now().Add(20 * time.Second); service.handshakes.count.Held() < handshakesRoom; time.Sleep(time.Millisecond) { // sleep-ok: polled
		if time.Now().After(until) {
			t.Fatal("the room was not taken")
		}
	}
	other, began := newFetchRig(t), time.Now()
	got := other.read(other.fetch(other.pin(good.url("https", "/"), "fetch", ""), "GET", "/", nil, nil), true)
	if took := time.Since(began); got.end != "" || took > handshakeStands+1500*time.Millisecond {
		t.Fatalf("another home's fetch ended %q after %v", got.end, took)
	}
}
