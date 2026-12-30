// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
)

// roomOf is a request of home's for all of its share, which ended hears of as it gives
// way.
func roomOf(t *testing.T, a *asks, home string, ended chan<- string) *request {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	r, ok := a.take(ctx, home, a.share, func(r *request) { ended <- home; r.gone() })
	if !ok {
		t.Fatalf("%s has no room", home)
	}
	return r
}

// moving has r move until the test ends, a little at a time.
func moving(t *testing.T, r *request) {
	stop := make(chan struct{})
	t.Cleanup(func() { close(stop) })
	go func() {
		for {
			select {
			case <-stop:
				return
			case <-time.After(20 * time.Millisecond):
				r.goes(nil)
			}
		}
	}()
}

// Where there is no room, what stood still for the longest gives way, and what moves
// does not, whoever's either is; where there is room, nothing does.
func TestWhatStandsStillGivesWayToWhatWaits(t *testing.T) {
	a := newAsks()
	a.still = 400 * time.Millisecond
	ended := make(chan string, 8)
	held := []*request{roomOf(t, a, "still", ended)}
	for _, home := range []string{"one", "two", "three"} {
		r := roomOf(t, a, home, ended)
		moving(t, r)
		held = append(held, r)
	}
	time.Sleep(2 * a.still) // sleep-ok: the time that ends one that stands still while another waits
	if len(ended) != 0 {
		t.Fatal("a request gave way with nobody waiting")
	}
	began := time.Now()
	held = append(held, roomOf(t, a, "another", ended))
	if took := time.Since(began); len(ended) != 1 || <-ended != "still" || took > a.still {
		t.Fatalf("after %v another had room, and %d more gave way", took, len(ended))
	}
	for _, r := range append(held, held...) {
		r.gone()
	}
	if held := a.count.Held(); held != 0 {
		t.Fatalf("%d bytes are held of nothing", held)
	}
}

// A home whose requests go on, however little at a time, has its share and no more:
// another home has room at once, and only its own wait.
func TestAHomeThatTricklesHasItsShareAlone(t *testing.T) {
	a := newAsks()
	a.still = 400 * time.Millisecond
	ended := make(chan string, 8)
	moving(t, roomOf(t, a, "trickles", ended))
	began := time.Now()
	for _, home := range []string{"one", "two", "three"} {
		moving(t, roomOf(t, a, home, ended))
	}
	if took := time.Since(began); took > a.still/2 || len(ended) != 0 {
		t.Fatalf("three other homes had room after %v, and %d gave way", took, len(ended))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*a.still)
	defer cancel()
	if _, ok := a.take(ctx, "trickles", a.holds(smallRequest+1), func(*request) {}); ok {
		t.Fatal("a home had more than its share")
	}
	if len(ended) != 0 {
		t.Fatal("what moves gave way")
	}
}

// Servers that take a request a little at a time, of three homes' runs, keep no other
// home's largest call waiting, nor its largest upload.
func TestServersThatTrickleKeepNoOtherHomeWaiting(t *testing.T) {
	stop := make(chan struct{})
	defer close(stop)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			_ = c.(*net.TCPConn).SetReadBuffer(4096)
			go func() {
				defer c.Close()
				for {
					select {
					case <-stop:
						return
					case <-time.After(200 * time.Millisecond):
						if _, err := c.Read(make([]byte, 2048)); err != nil {
							return
						}
					}
				}
			}()
		}
	}()
	url := "http://api.test:" + strconv.Itoa(ln.Addr().(*net.TCPAddr).Port) + "/x"
	long := func(o *runtimetest.AttemptOptions) {
		o.Timeout = 10 * time.Minute
		o.Limits = map[string]any{"timeout": "60s", "max_request_size": 10 << 20}
	}
	body := bytes.Repeat([]byte("b"), hostapi.MaxAnswerBytes)
	var others []*relayRig
	for range 3 {
		r := fetchRigOn(t, runtimetest.Start(t), long)
		others = append(others, r)
		for range 12 {
			r.fetch(r.pin(url, "fetch", ""), "POST", "/x", nil, body)
		}
	}
	// They have what the kernel keeps of theirs, and go on.
	for until := time.Now().Add(3 * time.Second); time.Now().Before(until); time.Sleep(20 * time.Millisecond) { // sleep-ok: the runners' own asking and answering
		for _, r := range others {
			r.drain()
		}
	}
	held := service.asks.count.Held()
	up := serveUpstream(t, reached)
	host := runtimetest.Start(t)
	host.Answer("tool_call", runtimetest.Ok("said"))
	r := fetchRigOn(t, host, long)
	began := time.Now()
	seq, _ := r.sendCall(call{op: "tool_call", args: map[string]any{"name": "t", "action": "read", "args": map[string]any{"text": strings.Repeat("a", 700<<10)}}})
	if got := r.answered(seq); got.status != 200 {
		t.Fatalf("another home's largest call was answered %+v", got)
	}
	called := time.Since(began)
	if got := r.read(r.fetch(r.pin(up.url("/x"), "fetch", ""), "POST", "/x", nil, body), true); got.end != "" || got.status != 200 {
		t.Fatalf("another home's largest upload ended %q", got.end)
	}
	t.Logf("its call took %v, and its upload as long as until %v", called, time.Since(began))
	if took := time.Since(began); took > 3*time.Second {
		t.Fatalf("another home waited %v beside %d bytes of others'", took, held)
	}
	if held < service.asks.share {
		t.Fatalf("the others held %d bytes: nothing stood in the way", held)
	}
	for _, o := range others {
		o.relay.stop()
		<-o.relay.done
	}
	waitFor(t, func() bool { return service.asks.count.Held() == 0 })
}

// A request that its server has, and thinks about, holds no room: others' may come and
// go beside it for as long as they like, and it is answered in the end.
func TestARequestItsServerHasDoesNotGiveWay(t *testing.T) {
	let, has := make(chan struct{}), make(chan struct{}, 16)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		_, _ = io.Copy(io.Discard, req.Body)
		has <- struct{}{}
		<-let
		_, _ = io.WriteString(w, "thought")
	}))
	defer srv.Close()
	url := "http://api.test:" + srv.URL[strings.LastIndex(srv.URL, ":")+1:] + "/x"
	r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute })
	var refs []uint64
	for range 12 {
		refs = append(refs, r.fetch(r.pin(url, "fetch", ""), "POST", "/x", nil, bytes.Repeat([]byte("b"), 700<<10)))
	}
	began := time.Now()
	waitFor(t, func() bool { r.drain(); return len(has) == len(refs) })
	if took := time.Since(began); took > standsStill/2 {
		t.Fatalf("their servers had them after %v", took)
	}
	waitFor(t, func() bool { return service.asks.count.Held() == 0 })
	close(let)
	for _, re := range refs {
		if got := r.read(re, true); got.end != "" || string(got.body) != "thought" {
			t.Fatalf("one ended %q with %q", got.end, got.body)
		}
	}
}

// Homes that take none of what their runs ask keep no other home's run waiting, with
// its largest call or a small one; and all of the room comes back.
func TestHomesThatTakeNothingOfWhatIsAskedKeepNobodyWaiting(t *testing.T) {
	never := make(chan struct{})
	defer close(never)
	large := map[string]any{"name": "t", "action": "read", "args": map[string]any{"text": strings.Repeat("a", 700<<10)}}
	var others []*relayRig
	for range 3 {
		host := runtimetest.Start(t)
		r := fetchRigOn(t, host)
		others = append(others, r)
		reach(t, openingOf(t, host), answers(func(*stream.Asked) { <-never }))
		for range 4 {
			r.sendCall(call{op: "tool_call", args: large})
		}
	}
	waitFor(t, func() bool { return service.asks.count.Held() >= 3*700<<10 })
	host := runtimetest.Start(t)
	host.Answer("tool_call", runtimetest.Ok("said"))
	r := fetchRigOn(t, host)
	began := time.Now()
	if got := r.answered(r.toolCall()); got.status != 200 || time.Since(began) > time.Second {
		t.Fatalf("a small call was answered %+v after %v", got, time.Since(began))
	}
	seq, _ := r.sendCall(call{op: "tool_call", args: large})
	if got := r.answered(seq); got.status != 200 {
		t.Fatalf("a large call was answered %+v", got)
	}
	if took := time.Since(began); took > standsStill/2 {
		t.Fatalf("a large call waited %v", took)
	}
	if n := len(host.Requests("tool_call")); n != 2 {
		t.Fatalf("the home saw %d calls", n)
	}
	for _, o := range others {
		o.relay.stop()
		<-o.relay.done
	}
	waitFor(t, func() bool { return service.asks.count.Held() == 0 })
}

// The longest call and the longest frame of a fetch have room, and give it back.
func TestTheLongestRequestsHaveRoom(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"max_request_size": 10 << 20} })
	r.host.Answer("tool_call", runtimetest.Ok("said"))
	body := []byte(strings.Repeat("b", hostapi.MaxAnswerBytes))
	for range 5 {
		if got := r.read(r.fetch(r.pin(up.url("/x"), "fetch", ""), "POST", "/x", nil, body), true); got.end != "" || got.status != 200 {
			t.Fatalf("the longest request ended %q", got.end)
		}
	}
	for _, seen := range up.requests() {
		if len(seen.body) != len(body) {
			t.Fatalf("the upstream had %d bytes", len(seen.body))
		}
	}
	waitFor(t, func() bool { return service.asks.count.Held() == 0 })
}
