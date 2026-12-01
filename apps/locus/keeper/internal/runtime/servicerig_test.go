// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"bufio"
	"bytes"
	"context"
	stdlog "log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The service's tests run it whole at its listener over HTTP: CYFR's
// stand-in (runtimetest.Host) serving the service's key, the keeper the
// pool's tests script (poolKeeper) over the direct launcher, its runners
// shell scripts (poolRunner) whose control lines the test hands their
// handles, or the checkout's runner, and every request signed with the
// service's dispatch key as CYFR signs it.

// serviceRig is one test's service and what it is reached through.
type serviceRig struct {
	t      *testing.T
	host   *runtimetest.Host
	key    runtimetest.ServiceKey
	keeper *poolKeeper
	svc    *Service
	url    string
	log    *testLog
	record string // where each shell runner writes each line it reads
	cancel context.CancelFunc
	nonces atomic.Int64
}

// testNonces is a nonce table by worker_api.json's rule (role.Nonces, which
// the runtime package cannot import), its window the header's.
type testNonces struct {
	mu    sync.Mutex
	until map[string]int64
}

func (n *testNonces) Fresh(nonce string, now int64) bool {
	n.mu.Lock()
	defer n.mu.Unlock()
	for seen, until := range n.until {
		if until < now {
			delete(n.until, seen)
		}
	}
	if _, seen := n.until[nonce]; seen {
		return false
	}
	n.until[nonce] = now + 2*30_000
	return true
}

// logLines is net/http's log, into the test's.
type logLines struct{ log *testLog }

func (l logLines) Write(p []byte) (int, error) {
	l.log.Error("%s", strings.TrimSuffix(string(p), "\n"))
	return len(p), nil
}

// startService starts a service for t over a poolKeeper, its runners shell
// runners recording what they read, shaped by each option.
func startService(t *testing.T, options ...func(*ServiceOptions)) *serviceRig {
	t.Helper()
	host := runtimetest.Start(t)
	key := runtimetest.NewServiceKey(t, testService)
	host.Serves(key)
	creds, err := NewCredentials(testService, key.Hex, host.URL)
	if err != nil {
		t.Fatal(err)
	}
	// The record's folder is made first, so it is removed last: after the
	// launcher has ended every runner writing to it.
	record := filepath.Join(t.TempDir(), "read")
	r := &serviceRig{t: t, host: host, key: key, keeper: newPoolKeeper(t), log: &testLog{}, record: record}
	o := ServiceOptions{
		Credentials: creds, Boot: testBoot, Keeper: r.keeper, Host: NewHostClient(),
		Count:   count.New(int64(locusroles.Runtime.Memory.Answering)),
		IdleTTL: 15 * time.Minute, WatchdogGrace: 5 * time.Second, ReleaseGraceMs: 2000,
		Nonces: &testNonces{until: map[string]int64{}}, Log: r.log,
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
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := listener.NewServer(svc.Handler(), stdlog.New(logLines{r.log}, "", 0))
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	r.url = "http://" + ln.Addr().String()
	return r
}

// realRunners runs the service's runners as the checkout's runner.
func realRunners(o *ServiceOptions) { o.pool = func(po *PoolOptions) { po.Command = nil } }

// attempt mints an attempt of the rig's service and boot running c.
func (r *serviceRig) attempt(c []byte, options ...func(*runtimetest.AttemptOptions)) runtimetest.Attempt {
	o := runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Component: c}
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

// sign is the header CYFR signs body with for the rig's service now, under
// a fresh nonce.
func (r *serviceRig) sign(body []byte) string {
	nonce := "n_" + strconv.FormatInt(r.nonces.Add(1), 10) + "_" + strconv.FormatInt(time.Now().UnixNano(), 36)
	return runtimetest.SignRequest(r.t, r.key, testService, testBoot, time.Now().UnixMilli(), nonce, body)
}

// call posts callback's request with args, signed, on a connection of its
// own, and answers the status and the answer's bytes.
func (r *serviceRig) call(callback string, args any) (int, string) {
	r.t.Helper()
	body, err := wirejson.Write(workerwire.RequestBody(callback, args))
	if err != nil {
		r.t.Fatal(err)
	}
	return r.post(workerwire.WorkerRoute(callback), r.sign(body), body)
}

// post posts body to path with header as its auth header.
func (r *serviceRig) post(path, header string, body []byte) (int, string) {
	r.t.Helper()
	req, err := http.NewRequest(http.MethodPost, r.url+path, bytes.NewReader(body))
	if err != nil {
		r.t.Fatal(err)
	}
	if header != "" {
		req.Header.Set(workerwire.AuthHeader, header)
	}
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}, Timeout: 90 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		r.t.Fatalf("%s: %v", path, err)
	}
	defer resp.Body.Close()
	var b bytes.Buffer
	_, _ = b.ReadFrom(resp.Body)
	return resp.StatusCode, b.String()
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
