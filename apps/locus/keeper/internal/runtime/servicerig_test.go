// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The service's tests run it whole behind its port: a home a test scripts
// (runtimetest.Host), known by its file, which dials it and asks it over its
// stream, the keeper the pool's tests script (poolKeeper) over the direct
// launcher, and its runners shell scripts (poolRunner) whose control lines
// the test hands their handles, or the checkout's runner.

// serviceRig is one test's service and what it is reached through.
type serviceRig struct {
	t      *testing.T
	host   *runtimetest.Host
	key    runtimetest.ServiceKey
	keeper *poolKeeper
	svc    *Service
	homes  *Homes
	folder locushomes.Folder
	// address and loci are where the service is and who it is, as a home
	// reads them, and welcome and stream what host's hello came to.
	address string
	loci    map[string]ed25519.PublicKey
	welcome locusstream.Welcome
	stream  *stream.Stream
	log     *testLog
	record  string // where each shell runner writes each line it reads
	cancel  context.CancelFunc
}

// startService starts a service for t over a poolKeeper, its runners shell
// runners recording what they read, shaped by each option, and the stream of
// a home it knows.
func startService(t *testing.T, options ...func(*ServiceOptions)) *serviceRig {
	t.Helper()
	return startServiceFor(t, runtimetest.Start(t), options...)
}

// startServiceFor is startService whose home is host.
func startServiceFor(t *testing.T, host *runtimetest.Host, options ...func(*ServiceOptions)) *serviceRig {
	t.Helper()
	r := startServiceAlone(t, host, options...)
	r.welcome, r.stream = r.dials(r.host)
	return r
}

// startServiceAlone is startServiceFor before the home dialled.
func startServiceAlone(t *testing.T, host *runtimetest.Host, options ...func(*ServiceOptions)) *serviceRig {
	t.Helper()
	// The record's folder is made first, so it is removed last: after the
	// launcher has ended every runner writing to it.
	record := filepath.Join(t.TempDir(), "read")
	r := &serviceRig{t: t, host: host, key: host.Key(testService), keeper: newPoolKeeper(t), log: &testLog{}, record: record}
	r.folder = r.keeper.inner.homes
	host.Known(r.folder)
	o := ServiceOptions{
		ServiceID: testService, Boot: testBoot, Keeper: r.keeper,
		Count:   count.New(int64(locusroles.Runtime.Memory.Answering)),
		IdleTTL: 15 * time.Minute, WatchdogGrace: 5 * time.Second, ReleaseGraceMs: 2000,
		Log:  r.log,
		pool: func(po *PoolOptions) { po.Command = poolRunner(r.record) },
	}
	for _, option := range options {
		option(&o)
	}
	ctx, cancel := context.WithCancel(context.Background())
	r.cancel = cancel
	t.Cleanup(cancel)
	svc, err := StartService(ctx, o)
	if err != nil {
		t.Fatalf("the service did not start: %v", err)
	}
	r.svc = svc
	if r.homes, err = NewHomes(ctx, svc, o.Keeper, r.log); err != nil {
		t.Fatalf("the service knows no homes: %v", err)
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = r.homes.Serve(ln) }()
	t.Cleanup(func() { _ = ln.Close() })
	r.address = ln.Addr().String()
	public, err := os.ReadFile(r.folder.Public())
	if err != nil {
		t.Fatal(err)
	}
	if r.loci, err = locushomes.ReadPublic(public); err != nil {
		t.Fatal(err)
	}
	return r
}

// dials makes host's stream to the service.
func (r *serviceRig) dials(host *runtimetest.Host) (locusstream.Welcome, *stream.Stream) {
	r.t.Helper()
	welcome, s, err := host.Dial(r.address, r.loci, host.Key(testService))
	if err != nil {
		r.t.Fatalf("the home was not welcomed: %v; the log: %v", err, r.log.all())
	}
	return welcome, s
}

// opening is what of host is here.
func (r *serviceRig) opening(host *runtimetest.Host) *Opening {
	r.homes.mu.Lock()
	it := r.homes.homes[host.Home]
	r.homes.mu.Unlock()
	if it == nil {
		return nil
	}
	it.turn <- struct{}{}
	defer func() { <-it.turn }()
	return it.opening
}

// realRunners runs the service's runners as the checkout's runner.
func realRunners(o *ServiceOptions) { o.pool = func(po *PoolOptions) { po.Command = nil } }

// attempt mints an attempt of the rig's service and boot running c.
func (r *serviceRig) attempt(c []byte, options ...func(*runtimetest.AttemptOptions)) runtimetest.Attempt {
	o := runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: c}
	for _, option := range options {
		option(&o)
	}
	return r.host.Attempt(o)
}

// startArgs are a's start's args, its keys sealed for the rig's service.
func (r *serviceRig) startArgs(a runtimetest.Attempt) map[string]any {
	return map[string]any{
		"assignment": a.Assignment.Token, "input": string(a.Input),
		"sealed_keys": runtimetest.SealedKeys(r.t, r.key, a),
	}
}

// call asks the service for callback with args over the home's stream, and
// answers the status and the answer's bytes.
func (r *serviceRig) call(callback string, args any) (int, string) {
	r.t.Helper()
	body, err := wirejson.Write(workerwire.RequestBody(callback, args))
	if err != nil {
		r.t.Fatal(err)
	}
	return askOver(r.t, r.stream, callback, body)
}

// askOver asks op with body over s.
func askOver(t *testing.T, s *stream.Stream, op string, body []byte) (int, string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	reply, err := s.Ask(ctx, op, "", body)
	if err != nil {
		t.Fatalf("%s: %v", op, err)
	}
	b, err := io.ReadAll(reply.Body)
	if err != nil {
		t.Fatalf("%s's answer: %v", op, err)
	}
	return reply.Status, string(b)
}

// start posts a's start.
func (r *serviceRig) start(a runtimetest.Attempt) (int, string) {
	r.t.Helper()
	return r.call("start", r.startArgs(a))
}

// started posts a's start, and fails the test unless it is answered ok.
func (r *serviceRig) started(a runtimetest.Attempt) {
	r.t.Helper()
	if status, answer := r.start(a); status != 200 || answer != `{"v":4,"ok":true}` {
		r.t.Fatalf("the start was answered %d %s; the log: %v", status, answer, r.log.all())
	}
}

// kill posts a kill of execution.
func (r *serviceRig) kill(execution string) (int, string) {
	r.t.Helper()
	return r.call("kill", map[string]any{"execution_id": execution})
}

// status is the service's status as its answer carries it.
func (r *serviceRig) status() map[string]any {
	r.t.Helper()
	code, answer := r.call("status", map[string]any{})
	o, err := wirejson.Object([]byte(answer))
	if code != 200 || err != nil {
		r.t.Fatalf("the status was answered %d %s", code, answer)
	}
	st, _ := o["ok"].(map[string]any)
	return st
}

// attempts are the attempts the service's status names.
func (r *serviceRig) attempts() []string {
	r.t.Helper()
	var out []string
	for _, a := range r.status()["attempts"].([]any) {
		out = append(out, a.(string))
	}
	return out
}

// recorded are the lines every shell runner read, each after its id.
func (r *serviceRig) recorded() []string {
	data, _ := os.ReadFile(r.record)
	var out []string
	s := bufio.NewScanner(bytes.NewReader(data))
	s.Buffer(nil, 64<<20)
	for s.Scan() {
		out = append(out, s.Text())
	}
	return out
}

// given are the runners whose control channel carried a's assignment, by
// the record each shell runner keeps.
func (r *serviceRig) given(a runtimetest.Attempt) []string {
	var out []string
	for _, line := range r.recorded() {
		if id, rest, ok := strings.Cut(line, " "); ok && strings.Contains(rest, a.Assignment.Token) {
			out = append(out, id)
		}
	}
	return out
}

// runnerOf is the runner the pool holds busy for execution.
func (r *serviceRig) runnerOf(execution string) *Handle {
	r.t.Helper()
	var h *Handle
	r.waitUntil("a runner busy on "+execution, func() bool {
		for _, p := range r.svc.pool.Runners() {
			if p.State == "busy" && p.ExecutionID == execution {
				h = p.Handle
				return true
			}
		}
		return false
	})
	return h
}

// stateOf is h's state in the pool, "" once it left.
func (r *serviceRig) stateOf(h *Handle) string {
	for _, p := range r.svc.pool.Runners() {
		if p.Handle == h {
			return p.State
		}
	}
	return ""
}

// spawnOf is h's spawn, once the keeper made it.
func (r *serviceRig) spawnOf(h *Handle) *poolSpawn {
	r.t.Helper()
	var ps *poolSpawn
	r.waitUntil("runner "+h.ID()+"'s spawn", func() bool {
		r.keeper.mu.Lock()
		defer r.keeper.mu.Unlock()
		ps = r.keeper.spawns[h.ID()]
		return ps != nil
	})
	return ps
}

// frame hands h's handle the runner's control lines of messages.
func (r *serviceRig) frame(h *Handle, messages ...runnerwire.Message) {
	r.t.Helper()
	var lines []byte
	for _, m := range messages {
		line, err := runnerwire.Encode(m)
		if err != nil {
			r.t.Fatal(err)
		}
		lines = append(lines, line...)
	}
	r.spawnOf(h).inject(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl, Data: lines})
}

// say writes word to h's shell runner's control channel.
func (r *serviceRig) say(h *Handle, word string) {
	r.t.Helper()
	if err := r.spawnOf(h).scriptedSpawn.Write(context.Background(), frame.StreamControl, []byte(word+"\n")); err != nil {
		r.t.Fatal(err)
	}
}

// reports are the runner_exited reports the host saw, oldest first.
func (r *serviceRig) reports() []map[string]any {
	var out []map[string]any
	for _, req := range r.host.Requests("runner_exited") {
		if req.Refused == "" {
			out = append(out, req.Args)
		}
	}
	return out
}

// report is the one report the host saw, once it saw one; and none follows
// it while the service has none in flight.
func (r *serviceRig) report() map[string]any {
	r.t.Helper()
	r.waitUntil("a runner_exited", func() bool { return len(r.reports()) > 0 })
	r.awaitReports()
	if got := r.reports(); len(got) != 1 {
		r.t.Fatalf("the host saw %d reports: %v", len(got), got)
	}
	return r.reports()[0]
}

// awaitReports waits until no report is in flight.
func (r *serviceRig) awaitReports() {
	r.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), bounded)
	defer cancel()
	if err := r.svc.AwaitReports(ctx); err != nil {
		r.t.Fatalf("a report stayed in flight: %v", err)
	}
}

// waitUntil waits for cond within a bound sized for a loaded runner.
func (r *serviceRig) waitUntil(what string, cond func() bool) {
	r.t.Helper()
	deadline := time.Now().Add(bounded)
	for !cond() {
		if time.Now().After(deadline) {
			r.t.Fatalf("no %s within %v; the log: %v", what, bounded, r.log.all())
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded condition's poll
	}
}

// attemptsOf are a report's attempts.
func attemptsOf(report map[string]any) []string {
	var out []string
	for _, a := range report["attempts"].([]any) {
		out = append(out, a.(string))
	}
	return out
}
