// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The listener's door below its callbacks: what net/http would answer
// itself, its bounds and its timeouts, and the spellings and framings it
// answers otherwise than the Elixir listener (each a stated difference;
// CYFR sends none of them).

// raw sends request on a connection of its own to addr and reads one answer
// within wait.
func raw(t *testing.T, addr, request string, wait time.Duration) (answered, error) {
	t.Helper()
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	go func() { _, _ = io.WriteString(c, request) }()
	_ = c.SetReadDeadline(time.Now().Add(wait))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		return answered{}, err
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	return answered{status: resp.StatusCode, header: resp.Header, close: resp.Close, body: string(b)}, nil
}

func doorListener(t *testing.T) (string, runtimetest.ServiceKey) {
	t.Helper()
	key := runtimetest.NewServiceKey(t, testService)
	addr, _ := bareListener(t, key.Hex, &reportKeeper{asked: make(chan protocol.Request, 4)})
	return addr, key
}

// An unsigned OPTIONS * is refused as any unknown request is: 404
// not_found, its connection closed, as Elixir's listener answers it; never
// net/http's own 200 on a connection kept open (the review's check).
func TestAnOptionsStarIsRefusedAsAnyUnknownRequest(t *testing.T) {
	addr, _ := doorListener(t)
	a, err := raw(t, addr, "OPTIONS * HTTP/1.1\r\nHost: worker\r\nContent-Length: 4\r\n\r\nbody", 5*time.Second)
	if err != nil || a.status != 404 || a.body != notFoundAnswer || !a.close {
		t.Fatalf("OPTIONS * was answered %+v, %v", a, err)
	}
}

// The server waits ReadTimeout for a request's head and for a
// connection's next request, bounds the head at MaxHeaderBytes, and lets
// the handler answer every request: the values the listener's server is
// made with (no test waits out 60 s).
func TestTheListenersServerIsMadeWithItsHeadsAndIdleWaitsAndItsHeadsBound(t *testing.T) {
	srv := NewServer(nil, nil)
	if srv.ReadHeaderTimeout != 60*time.Second || srv.IdleTimeout != 60*time.Second || srv.ReadTimeout != 0 ||
		srv.WriteTimeout != 0 || srv.MaxHeaderBytes != 510_000 || !srv.DisableGeneralOptionsHandler {
		t.Fatalf("the server is made with %+v", srv)
	}
	if ReadTimeout != 60*time.Second || BodyTimeout != 15*time.Second {
		t.Fatalf("the timings are %v and %v", ReadTimeout, BodyTimeout)
	}
}

// A head past MaxHeaderBytes (and net/http's 4,096 bytes of slack) is
// refused 431 before anything of it is the handler's.
func TestAHeadPastItsBoundIsRefused431(t *testing.T) {
	addr, _ := doorListener(t)
	pad := strings.Repeat("x", MaxHeaderBytes+4096+1)
	a, err := raw(t, addr, "POST /worker/v1/status HTTP/1.1\r\nHost: worker\r\nX-Pad: "+pad+"\r\nContent-Length: 0\r\n\r\n", 10*time.Second)
	if err != nil || a.status != http.StatusRequestHeaderFieldsTooLarge {
		t.Fatalf("a head past its bound was answered %+v, %v", a, err)
	}
}

// A request's whole body must arrive within BodyTimeout of its head, as
// Bandit reads a declared body in one receive: one trickled a byte a second
// is answered 408, empty, its connection closed, at BodyTimeout, never read
// on for as long as its sender keeps on.
func TestABodyThatDoesNotArriveWholeWithinItsTimeIsAnswered408(t *testing.T) {
	addr, key := doorListener(t)
	body := []byte(strings.Repeat(" ", 20) + `{"args":{},"op":"status","v":3}`)
	header := runtimetest.SignRequest(t, key, testService, testBoot, time.Now().UnixMilli(), "n_trickle", body)
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := fmt.Fprintf(c, "POST /worker/v1/status HTTP/1.1\r\nHost: worker\r\nContent-Length: %d\r\n%s: %s\r\n\r\n", len(body), workerwire.AuthHeader, header); err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	go func() {
		for _, b := range body {
			if _, err := c.Write([]byte{b}); err != nil {
				return
			}
			time.Sleep(time.Second) // sleep-ok: a sender trickling its body a byte a second
		}
	}()
	_ = c.SetReadDeadline(time.Now().Add(BodyTimeout + 20*time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	took := time.Since(start)
	if err != nil {
		t.Fatalf("no answer: %v", err)
	}
	b, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusRequestTimeout || len(b) != 0 || !resp.Close ||
		took < BodyTimeout-time.Second || took > BodyTimeout+5*time.Second {
		t.Fatalf("answered %d %q (closes %v) after %v", resp.StatusCode, b, resp.Close, took)
	}
}

// What Go answers where the Elixir listener answers otherwise, each a
// stated difference; CYFR sends none of these:
//   - the pool route spelled with a trailing slash, doubled slashes or a
//     percent-encoded letter, and an absolute-form target on either route:
//     Plug.Router matches them, Go answers 404 and closes;
//   - chunked beside a Content-Length, and two equal Content-Length
//     headers: Bandit answers 400 before the plug runs, Go reads the body
//     and serves the request;
//   - a request line of 10,100 bytes, a header of 10,100 and 61 headers,
//     within MaxHeaderBytes: Bandit answers 414 or 431, Go serves them.
func TestTheSpellingsAndFramingsGoAnswersOtherwiseThanElixir(t *testing.T) {
	addr, _ := doorListener(t)
	headers := strings.Repeat("X-Many: x\r\n", 61)
	for _, c := range []struct {
		why, request string
		status       int
		body         string
		closes       bool
	}{
		{"the pool route with a trailing slash", "POST /locus/v1/pool/ HTTP/1.1\r\nHost: w\r\nContent-Length: 0\r\n\r\n", 404, notFoundAnswer, true},
		{"the pool route with doubled slashes", "POST //locus/v1/pool HTTP/1.1\r\nHost: w\r\nContent-Length: 0\r\n\r\n", 404, notFoundAnswer, true},
		{"the pool route with an inner doubled slash", "POST /locus//v1/pool HTTP/1.1\r\nHost: w\r\nContent-Length: 0\r\n\r\n", 404, notFoundAnswer, true},
		{"the pool route with an encoded letter", "POST /locus/v1/%70ool HTTP/1.1\r\nHost: w\r\nContent-Length: 0\r\n\r\n", 404, notFoundAnswer, true},
		{"a worker route in absolute form", "POST http://" + addr + "/worker/v1/status HTTP/1.1\r\nHost: w\r\nContent-Length: 0\r\n\r\n", 404, notFoundAnswer, true},
		{"the pool route in absolute form", "POST http://" + addr + "/locus/v1/pool HTTP/1.1\r\nHost: w\r\nContent-Length: 0\r\n\r\n", 404, notFoundAnswer, true},
		{"chunked beside a Content-Length", "POST /worker/v1/status HTTP/1.1\r\nHost: w\r\nContent-Length: 2\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n", 401, malformedAnswer, true},
		{"two equal Content-Length headers", "POST /worker/v1/status HTTP/1.1\r\nHost: w\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}", 401, malformedAnswer, true},
		{"a request line of 10,100 bytes", "POST /worker/v1/status?" + strings.Repeat("q", 10_100) + " HTTP/1.1\r\nHost: w\r\nContent-Length: 0\r\n\r\n", 401, malformedAnswer, true},
		{"a header of 10,100 bytes", "POST /worker/v1/status HTTP/1.1\r\nHost: w\r\nX-Pad: " + strings.Repeat("x", 10_100) + "\r\nContent-Length: 0\r\n\r\n", 401, malformedAnswer, true},
		{"61 headers", "POST /worker/v1/status HTTP/1.1\r\nHost: w\r\n" + headers + "Content-Length: 0\r\n\r\n", 401, malformedAnswer, true},
	} {
		a, err := raw(t, addr, c.request, 10*time.Second)
		if err != nil || a.status != c.status || a.body != c.body || a.close != c.closes {
			t.Errorf("%s: answered %+v, %v; want %d %s (closes %v)", c.why, a, err, c.status, c.body, c.closes)
		}
	}
}
