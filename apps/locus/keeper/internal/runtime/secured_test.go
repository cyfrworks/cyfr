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
)

// record is one of n bytes, as TLS has it.
func record(n int) []byte { return append([]byte{22, 3, 3, byte(n >> 8), byte(n)}, make([]byte, n)...) }

// What a server says is handed on a record at a time, however long a read asks for; and
// one that says more than maxOwn with none of its answer among it is read no further,
// while any amount goes on that has.
func TestAServerSaysNoMoreForTLSAloneThanIsKept(t *testing.T) {
	var all []byte
	for _, n := range []int{100, 16_000, 1, 16_000, 600, 600} {
		all = append(all, record(n)...)
	}
	r := &records{from: bytes.NewReader(all)}
	var read []int
	buf := make([]byte, 64<<10)
	for {
		n, err := r.Read(buf)
		if err != nil {
			if !errors.Is(err, errLongOwn) {
				t.Fatalf("after %v: %v", read, err)
			}
			break
		}
		read = append(read, n)
	}
	equal(t, "what was read", read, []int{5, 100, 5, 16_000, 5, 1, 5, 16_000, 5, 600})
	r = &records{from: bytes.NewReader(bytes.Repeat(record(16_000), 50))}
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

// A runner has eight fetches over https open at once, and what is past that waits until one
// of them is over; its attached fetches wait for none of it. Over http it has sixteen.
func TestAFetchOverHTTPSCountsAsTwo(t *testing.T) {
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
	for range 10 {
		all = append(all, r.fetch(r.pin(secure, "fetch", ""), "GET", "/x", nil, nil))
	}
	if n := open(time.Second); n != runnerwire.MaxFetches/securedPlaces {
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
	if n := open(time.Second); n != runnerwire.MaxFetches {
		t.Fatalf("%d fetches over http are open at once", n)
	}
	close(ends)
	for _, re := range all {
		if got := r.read(re, true); got.end != "" || string(got.body) != "ok" {
			t.Fatalf("one of them ended %q with %q", got.end, got.body)
		}
	}
}
