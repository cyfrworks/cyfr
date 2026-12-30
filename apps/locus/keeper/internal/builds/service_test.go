// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package builds

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
)

// The builds service over HTTP, its builds on a keeper the test plays:
// the owner's order, what it gives back on each path, and when.

// bounded is a wait sized for a loaded host.
const bounded = 30 * time.Second

// waitFor waits for cond, bounded for a loaded host.
func waitFor(t *testing.T, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(bounded)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("%s did not come within %v", what, bounded)
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: a bounded poll of a state only the service's counters show
	}
}

// buildKeeper is a keeper the test plays for the service: each place
// answered as place says (at once, by default), each spawn a scripted one
// the test drives, what each home is known by as homes says, mute the ones it
// cannot say of, and the pool route's report as ask says.
type buildKeeper struct {
	mu     sync.Mutex
	homes  map[string]macenvelope.Key
	mute   map[string]bool
	keyed  map[string]int // how often each home was asked after
	place  func(context.Context, protocol.Request) (Placed, error)
	ask    func(protocol.Request) (any, error)
	places []protocol.Request
	drops  []string
	spawns chan keptSpawn
}

// keptSpawn is a spawn the keeper made, and the request it was made for.
type keptSpawn struct {
	*scriptedSpawn
	req protocol.Request
}

func newBuildKeeper() *buildKeeper {
	return &buildKeeper{homes: map[string]macenvelope.Key{}, mute: map[string]bool{}, keyed: map[string]int{}, spawns: make(chan keptSpawn, 16)}
}

// set changes what the keeper says.
func (k *buildKeeper) set(change func()) { k.mu.Lock(); defer k.mu.Unlock(); change() }

func (k *buildKeeper) timesKeyed(home string) int {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.keyed[home]
}

// homeKey answers a home_key, as the keeper reads the home's file then.
func (k *buildKeeper) homeKey(req protocol.Request) (any, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.keyed[req.HomeID]++
	key, known := k.homes[req.HomeID]
	switch {
	case k.mute[req.HomeID]:
		return nil, &keeperclient.Refusal{Code: protocol.CodeUnavailable}
	case !known:
		return nil, &keeperclient.Refusal{Code: protocol.CodeUnknownHome}
	}
	return protocol.NewHomeKeyed(req.ID, string(key.AppendHex(nil))), nil
}

func (k *buildKeeper) Place(ctx context.Context, req protocol.Request) (Placed, error) {
	k.mu.Lock()
	k.places = append(k.places, req)
	place := k.place
	k.mu.Unlock()
	if place != nil {
		return place(ctx, req)
	}
	return Placed{MemoryBytes: 1 << 30}, nil
}

func (k *buildKeeper) Spawn(req protocol.Request) (Spawn, error) {
	sp := newScriptedSpawn()
	k.spawns <- keptSpawn{sp, req}
	return sp, nil
}

func (k *buildKeeper) Drop(id string) {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.drops = append(k.drops, id)
}

func (k *buildKeeper) Ask(_ context.Context, req protocol.Request) (any, error) {
	if req.Type == protocol.TypeHomeKey {
		return k.homeKey(req)
	}
	k.mu.Lock()
	ask := k.ask
	k.mu.Unlock()
	if ask == nil {
		return nil, &keeperclient.Refusal{Code: protocol.CodeUnavailable}
	}
	return ask(req)
}

// asked is what the keeper was asked so far: its places and its drops.
func (k *buildKeeper) asked() ([]protocol.Request, []string) {
	k.mu.Lock()
	defer k.mu.Unlock()
	return append([]protocol.Request(nil), k.places...), append([]string(nil), k.drops...)
}

// dropped waits for the keeper to have been asked n drops, and answers
// its places and its drops: a refused build's place is dropped once its
// refusal is written, as own drops it.
func (k *buildKeeper) dropped(t *testing.T, n int) ([]protocol.Request, []string) {
	t.Helper()
	waitFor(t, fmt.Sprintf("%d drops", n), func() bool { _, drops := k.asked(); return len(drops) >= n })
	return k.asked()
}

// spawned is the keeper's next spawn, bounded.
func (k *buildKeeper) spawned(t *testing.T) keptSpawn {
	t.Helper()
	select {
	case sp := <-k.spawns:
		return sp
	case <-time.After(bounded):
		t.Fatal("no build was spawned")
		return keptSpawn{}
	}
}

// releasedWith is the graces the spawn's release was asked with.
func (s keptSpawn) releasedWith() []int64 {
	_, released, _ := s.state()
	return released
}

// nonceTable is a listener's nonces, as role.Nonces keeps them.
type nonceTable struct {
	mu   sync.Mutex
	seen map[string]bool
}

func (n *nonceTable) Fresh(home, nonce string, _ int64) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	if n.seen[home+" "+nonce] {
		return false
	}
	n.seen[home+" "+nonce] = true
	return true
}

// serviceRig is a builds service on a loopback listener of the test's, and the
// home whose requests it is asked with, with the key that home is known by.
type serviceRig struct {
	t    *testing.T
	s    *Service
	k    *buildKeeper
	log  *testLog
	addr string
	home string
	key  macenvelope.Key
	wrap func(http.Handler) http.Handler
}

// vectorHome is the home every header of locus_builds.json is of.
const vectorHome = "abcdefghijklmnop"

// vectorKeys are locus_builds.json's secret of that home, and the request key
// the builds role is given of it.
func vectorKeys(t *testing.T) (secret, request macenvelope.Key) {
	t.Helper()
	var v struct {
		KeyHex        string `json:"key_hex"`
		RequestKeyHex string `json:"request_key_hex"`
	}
	wiretest.Load(t, "locus_builds.json", &v)
	secret, ok := macenvelope.DecodeRoot(v.KeyHex)
	request, is := macenvelope.DecodeRoot(v.RequestKeyHex)
	if !ok || !is {
		t.Fatal("the vectors' keys")
	}
	return secret, request
}

// startService starts a builds service of two slots whose keeper the test
// plays and whose Rust toolchain is a stub that answers, as setup changes
// it, its handler wrapped as wrap says.
func startService(t *testing.T, setup func(*ServiceOptions), wrap func(http.Handler) http.Handler) *serviceRig {
	t.Helper()
	withRust(t)
	_, key := vectorKeys(t)
	r := &serviceRig{t: t, k: newBuildKeeper(), log: &testLog{}, home: vectorHome, key: key}
	r.k.homes[r.home] = r.key
	o := ServiceOptions{
		Keys: homekeys.New(r.k, ""), TimeoutMs: 270_000, Cap: 2, Keeper: r.k, Log: r.log,
		Count:  count.New(int64(*locusroles.Builds.Memory.Answering)),
		Nonces: &nonceTable{seen: map[string]bool{}},
	}
	if setup != nil {
		setup(&o)
	}
	svc, err := NewService(t.Context(), o)
	if err != nil {
		t.Fatal(err)
	}
	r.s = svc
	var h http.Handler = r.s.Handler()
	if wrap != nil {
		h = wrap(h)
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := listener.NewServer(h, stdlog.New(io.Discard, "", 0))
	go func() { _ = srv.Serve(listener.Accepting(ln)) }()
	t.Cleanup(func() { _ = srv.Close() })
	r.addr = ln.Addr().String()
	return r
}

// buildBody is a build request of athanor's, its deadline in ms from now,
// its sources path and text pairs.
func buildBody(athanor, language, target string, deadline time.Duration, files ...string) []byte {
	sources := []map[string]string{}
	for i := 0; i+1 < len(files); i += 2 {
		sources = append(sources, map[string]string{"path": files[i], "base64": base64.StdEncoding.EncodeToString([]byte(files[i+1]))})
	}
	b, _ := json.Marshal(map[string]any{
		"version": builderprotocol.Version, "athanor_id": athanor, "language": language, "target_type": target,
		"resolve": false, "deadline": time.Now().Add(deadline).UnixMilli(), "sources": sources,
	})
	return b
}

// rustBody is a Rust build of athanor's, its deadline in from now.
func rustBody(athanor string, in time.Duration) []byte {
	return buildBody(athanor, "rust", "reagent", in, "src/lib.rs", "pub fn f() {}")
}

// header is body's header, of the rig's home under its key, at the service's
// clock, with nonce.
func (r *serviceRig) header(body []byte, nonce string) string {
	r.t.Helper()
	return signed(r.t, r.home, r.key, r.s.o.Now().UnixMilli(), nonce, body)
}

// client is one request's connection and its answer as it comes.
type client struct {
	t     *testing.T
	c     net.Conn
	resp  *http.Response
	lines *bufio.Reader
}

// post sends a build request of body under header, its own connection,
// and reads its answer's head.
func (r *serviceRig) post(body []byte, header string) *client {
	r.t.Helper()
	c, err := net.Dial("tcp4", r.addr)
	if err != nil {
		r.t.Fatal(err)
	}
	r.t.Cleanup(func() { _ = c.Close() })
	fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s",
		builderprotocol.BuildRoute, macenvelope.AuthHeader, header, len(body), body)
	_ = c.SetReadDeadline(time.Now().Add(bounded))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		r.t.Fatalf("no answer: %v", err)
	}
	return &client{t: r.t, c: c, resp: resp, lines: bufio.NewReader(resp.Body)}
}

// attempt sends a build request of body under header and reads its
// answer's head, or why none came.
func (r *serviceRig) attempt(body []byte, header string) (*http.Response, error) {
	r.t.Helper()
	c, err := net.Dial("tcp4", r.addr)
	if err != nil {
		r.t.Fatal(err)
	}
	defer c.Close()
	fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: b\r\n%s: %s\r\nContent-Length: %d\r\n\r\n%s",
		builderprotocol.BuildRoute, macenvelope.AuthHeader, header, len(body), body)
	_ = c.SetReadDeadline(time.Now().Add(bounded))
	return http.ReadResponse(bufio.NewReader(c), nil)
}

// build posts a build of body under a header of its own nonce.
func (r *serviceRig) build(body []byte) *client {
	r.t.Helper()
	return r.post(body, r.header(body, fmt.Sprintf("n_%d", time.Now().UnixNano())))
}

// line is the answer's next line, "" at its end.
func (c *client) line() string {
	c.t.Helper()
	_ = c.c.SetReadDeadline(time.Now().Add(bounded))
	l, err := c.lines.ReadString('\n')
	if err != nil && err != io.EOF {
		c.t.Fatalf("the answer broke off: %v (read %q)", err, l)
	}
	return strings.TrimSuffix(l, "\n")
}

// rest is the answer's lines to its end.
func (c *client) rest() []string {
	c.t.Helper()
	var lines []string
	for l := c.line(); l != ""; l = c.line() {
		lines = append(lines, l)
	}
	return lines
}

// progressText is a progress line as its client reads it.
func progressText(t *testing.T, stage, message string) string {
	t.Helper()
	l, err := builderprotocol.EncodeProgress(stage, message)
	if err != nil {
		t.Fatal(err)
	}
	return string(l)
}

// refusalBytes is a refusal's line.
func refusalBytes(t *testing.T, r builderprotocol.Refusal) string {
	t.Helper()
	l, err := builderprotocol.EncodeRefusal(builderprotocol.Bounded(r))
	if err != nil {
		t.Fatal(err)
	}
	return string(l)
}

// running posts a Rust build of athanor's and reads its stream to the
// compiling line, its spawn made: what a running build's client has read.
func (r *serviceRig) running(athanor string, in time.Duration) (*client, keptSpawn) {
	r.t.Helper()
	c := r.build(rustBody(athanor, in))
	if c.resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(c.resp.Body)
		r.t.Fatalf("the build was answered %d %s", c.resp.StatusCode, b)
	}
	if got := c.line(); got != progressText(r.t, "preparing", "Preparing source files...") {
		r.t.Fatalf("the first line %s", got)
	}
	if got := c.line(); got != progressText(r.t, "compiling", "Compiling reagent (rust)...") {
		r.t.Fatalf("the second line %s", got)
	}
	return c, r.k.spawned(r.t)
}

// slotsHeld waits for the service to hold n slots.
func (r *serviceRig) slotsHeld(n int) {
	r.t.Helper()
	waitFor(r.t, fmt.Sprintf("%d slots held", n), func() bool { return r.s.slots.taken() == n })
}

// A client that closes mid-stream ends its request's context at once: its
// build is released with no grace within a second of the close, its slot
// is held until the keeper says the build is released, and goes back then
// with its count (plan 17.4).
func TestAClientThatLeavesMidStreamIsSeenAtOnceAndItsSlotGoesBackAtReleased(t *testing.T) {
	r := startService(t, nil, nil)
	c, sp := r.running("ath_a", time.Minute)
	sp.events <- attached()
	closed := time.Now()
	_ = c.c.Close()
	waitFor(t, "the release", func() bool { return len(sp.releasedWith()) > 0 })
	if took := time.Since(closed); took > time.Second {
		t.Errorf("the release came %v after the client left", took)
	}
	if got := sp.releasedWith(); len(got) != 1 || got[0] != 0 {
		t.Errorf("released with graces %v, want one with none", got)
	}
	if r.s.slots.taken() != 1 {
		t.Fatal("the slot went back before the keeper said the build was released")
	}
	sp.events <- released()
	r.slotsHeld(0)
	if held := r.s.o.Count.Held(); held != 0 {
		t.Fatalf("the count holds %d once the build is gone", held)
	}
}
