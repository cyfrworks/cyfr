// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// cyfrStub serves handler on loopback, counting the connections it took.
func cyfrStub(t *testing.T, handler http.HandlerFunc) (string, *atomic.Int64) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	var conns atomic.Int64
	srv := &http.Server{Handler: handler, ConnState: func(_ net.Conn, s http.ConnState) {
		if s == http.StateNew {
			conns.Add(1)
		}
	}}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	return "http://" + ln.Addr().String(), &conns
}

func post(h *HostClient, url string, room Room) Posted {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return h.Post(ctx, url, "renew", "the-header", []byte("the-body"), room)
}

// A call is posted to its callback's route with its header and its body
// unchanged, on a connection of its own, and answered with CYFR's status
// and bytes; the room is asked once, for the length the answer declares.
func TestACallIsPostedOnceOnAConnectionOfItsOwnAndAnsweredWithCYFRsBytes(t *testing.T) {
	var seen sync.Map
	url, conns := cyfrStub(t, func(w http.ResponseWriter, r *http.Request) {
		var body bytes.Buffer
		_, _ = body.ReadFrom(r.Body)
		seen.Store(r.URL.Path+" "+r.Header.Get(workerwire.AuthHeader)+" "+body.String(), true)
		_, _ = w.Write([]byte("sealed answer"))
	})
	h := NewHostClient()
	var asked []int64
	for range 3 {
		got := post(h, url, func(n int64) bool { asked = append(asked, n); return true })
		if got.Status != 200 || string(got.Body) != "sealed answer" || got.Unsent {
			t.Fatalf("a call answered %+v", got)
		}
	}
	if _, ok := seen.Load("/host/v1/renew the-header the-body"); !ok {
		t.Fatal("the call was not posted to its route with its header and body unchanged")
	}
	if n := conns.Load(); n != 3 {
		t.Fatalf("three calls took %d connections; each takes its own", n)
	}
	if len(asked) != 3 || asked[0] != int64(len("sealed answer")) {
		t.Fatalf("the room was asked %v", asked)
	}
}

// A call that reaches no connection is unsent, and so is one whose context
// ended before it was sent: nothing of either happened.
func TestACallThatReachedNoConnectionIsUnsent(t *testing.T) {
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	url := "http://" + ln.Addr().String()
	ln.Close()
	h := NewHostClient()
	if got := post(h, url, nil); !got.Unsent || got.Status != 0 {
		t.Fatalf("a call to no listener answered %+v", got)
	}
	live, _ := cyfrStub(t, func(w http.ResponseWriter, r *http.Request) { _, _ = w.Write([]byte("x")) })
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if got := h.Post(ctx, live, "renew", "h", nil, nil); !got.Unsent {
		t.Fatalf("a call whose deadline passed before it was sent answered %+v", got)
	}
}

// A call that was sent and met no answer is lost, never unsent: its effect
// may have happened.
func TestACallSentAndUnansweredIsLostNotUnsent(t *testing.T) {
	release := make(chan struct{})
	url, _ := cyfrStub(t, func(w http.ResponseWriter, r *http.Request) { <-release })
	defer close(release)
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	if got := NewHostClient().Post(ctx, url, "tool_call", "h", []byte("b"), nil); got.Unsent || got.Status != 0 {
		t.Fatalf("a call sent and unanswered answered %+v", got)
	}
}

// An answer past the bound, or one the count has no room for, is one that
// did not arrive when it is a 200; a refusal keeps its status and none of
// its body.
func TestAnAnswerPastTheBoundOrWithoutRoomDidNotArriveButARefusalKeepsItsStatus(t *testing.T) {
	big := bytes.Repeat([]byte("a"), hostapi.MaxAnswerBytes+1)
	for _, c := range []struct {
		status int
		body   []byte
		room   bool
		want   Posted
	}{
		{200, big, true, Posted{}},
		{413, big, true, Posted{Status: 413}},
		{200, []byte("fits"), false, Posted{}},
		{503, []byte("refusal"), false, Posted{Status: 503}},
		{200, bytes.Repeat([]byte("a"), hostapi.MaxAnswerBytes), true, Posted{Status: 200, Body: bytes.Repeat([]byte("a"), hostapi.MaxAnswerBytes)}},
	} {
		url, _ := cyfrStub(t, func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("content-length", strconv.Itoa(len(c.body)))
			w.WriteHeader(c.status)
			_, _ = w.Write(c.body)
		})
		got := post(NewHostClient(), url, func(int64) bool { return c.room })
		if got.Status != c.want.Status || !bytes.Equal(got.Body, c.want.Body) || got.Unsent {
			t.Errorf("a %d of %d bytes, room %v: %d, %d bytes", c.status, len(c.body), c.room, got.Status, len(got.Body))
		}
	}
}

// rawCYFR answers every call with answer's bytes once its head is read,
// then closes the connection, or holds it open while hold is.
func rawCYFR(t *testing.T, answer string, hold <-chan struct{}) string {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				req, err := http.ReadRequest(bufio.NewReader(c))
				if err != nil {
					return
				}
				_, _ = io.Copy(io.Discard, req.Body)
				_, _ = c.Write([]byte(answer))
				if hold != nil {
					<-hold
				}
			}()
		}
	}()
	return "http://" + ln.Addr().String()
}

// A refusal whose body is cut short of the length it declares, or is still
// being read at the call's deadline, did not arrive: it is answered with no
// status, as a lost answer, never with its status.
func TestARefusalWhoseBodyIsCutShortOrNotReadByItsDeadlineIsLost(t *testing.T) {
	for _, status := range []string{"413 Payload Too Large", "503 Service Unavailable"} {
		for _, body := range []string{"0123456789", ""} {
			url := rawCYFR(t, "HTTP/1.1 "+status+"\r\nContent-Length: 100\r\n\r\n"+body, nil)
			if got := post(NewHostClient(), url, func(int64) bool { return true }); got.Status != 0 || got.Unsent || len(got.Body) != 0 {
				t.Errorf("a %s cut short at %d bytes answered %+v", status, len(body), got)
			}
		}
	}
	hold := make(chan struct{})
	defer close(hold)
	url := rawCYFR(t, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 100\r\n\r\n0123", hold)
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	if got := NewHostClient().Post(ctx, url, "renew", "h", []byte("b"), nil); got.Status != 0 || got.Unsent {
		t.Errorf("a 413 still read at its deadline answered %+v", got)
	}
}

// An answer with no body asks the count for nothing; one that declares no
// length asks for the answer bound.
func TestAnAnswerAsksTheCountForWhatItDeclaresOrTheBound(t *testing.T) {
	empty, _ := cyfrStub(t, func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(200) })
	asked := 0
	if got := post(NewHostClient(), empty, func(int64) bool { asked++; return true }); got.Status != 200 || asked != 0 {
		t.Fatalf("an empty answer: %+v, the room asked %d times", got, asked)
	}
	chunked, _ := cyfrStub(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(200)
		_, _ = w.Write([]byte("part"))
		w.(http.Flusher).Flush()
		_, _ = w.Write([]byte("s"))
	})
	var declared int64
	if got := post(NewHostClient(), chunked, func(n int64) bool { declared = n; return true }); string(got.Body) != "parts" || declared != hostapi.MaxAnswerBytes {
		t.Fatalf("an answer of no declared length asked %d: %+v", declared, got)
	}
}

// No proxy the environment names and no redirect carries a call
// elsewhere: it reaches the address it names, and a redirect is its
// answer. The stub listens on an address of the machine's own that is not
// loopback, which Go's environment proxy would take.
func TestACallGoesWhereItNamesThroughNoProxyAndNoRedirect(t *testing.T) {
	ip := ownAddress(t)
	ln, err := net.Listen("tcp", net.JoinHostPort(ip, "0"))
	if err != nil {
		t.Fatal(err)
	}
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "http://127.0.0.1:1/elsewhere", http.StatusFound)
	})}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	t.Setenv("HTTP_PROXY", "http://127.0.0.1:1")
	t.Setenv("http_proxy", "http://127.0.0.1:1")
	t.Setenv("NO_PROXY", "")
	t.Setenv("no_proxy", "")
	if got := post(NewHostClient(), "http://"+ln.Addr().String(), nil); got.Status != http.StatusFound {
		t.Fatalf("a call through the environment's proxy or a redirect answered %+v", got)
	}
}

// ownAddress is an IPv4 address of this machine's that is not loopback.
func ownAddress(t *testing.T) string {
	t.Helper()
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		t.Fatal(err)
	}
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok && !n.IP.IsLoopback() && n.IP.To4() != nil {
			return n.IP.String()
		}
	}
	t.Fatal("this machine has no IPv4 address but loopback")
	return ""
}

// A call dials CYFR over IPv4 alone: an address CYFR answers on over IPv6
// is never reached, and nothing of the call is sent.
func TestACallDialsCYFROverIPv4Alone(t *testing.T) {
	ln, err := net.Listen("tcp6", "[::1]:0")
	if err != nil {
		t.Skipf("this machine has no IPv6 loopback: %v", err)
	}
	var reached atomic.Int64
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { reached.Add(1) })}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	got := post(NewHostClient(), "http://"+ln.Addr().String(), nil)
	if !got.Unsent || got.Status != 0 || reached.Load() != 0 {
		t.Fatalf("a call to CYFR over IPv6 answered %+v, and CYFR saw %d calls", got, reached.Load())
	}
}
