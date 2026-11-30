// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"bytes"
	"context"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/listener"
	"io"
	stdlog "log"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The runtime service whole on the keeper's own server: a handler's failure
// is its own request's alone (the plan's third failure under the keeper,
// with real requests), its runners shell scripts in the keeper's runner
// pool.

// everyNonce is a nonce table that has seen none: each request here is
// signed afresh.
type everyNonce struct{}

func (everyNonce) Fresh(string, int64) bool { return true }

// panickingWriter fails the handler as it answers.
type panickingWriter struct{ http.ResponseWriter }

func (panickingWriter) WriteHeader(int) { panic("a handler failed as it answered") }

// panickingBody fails the handler as it reads the body.
type panickingBody struct{ io.ReadCloser }

func (panickingBody) Read([]byte) (int, error) { panic("a handler failed as it read") }

// logLines is net/http's log, into the test's.
type logLines struct{ log *runtimeLog }

func (l logLines) Write(p []byte) (int, error) {
	l.log.Error("%s", strings.TrimSuffix(string(p), "\n"))
	return len(p), nil
}

// A handler's panic fails its own request alone, before the service was
// asked or after it answered: that connection closes unanswered, the
// service holds what it was asked, the next requests are answered on new
// connections, and the runner the failed start was given ends reported, as
// any.
func TestAHandlersPanicFailsItsOwnRequestAloneUnderTheKeeper(t *testing.T) {
	ck := runtimeKeeper(t, 64<<30)
	host := runtimetest.Start(t)
	key := runtimetest.NewServiceKey(t, runtimeService)
	host.Serves(key)
	creds, err := runtime.NewCredentials(runtimeService, key.Hex, host.URL)
	if err != nil {
		t.Fatal(err)
	}
	log := &runtimeLog{}
	ctx, cancel := context.WithCancel(context.Background())
	keeper := &endedKeeper{Keeper: runtime.Keepers(ck.client)}
	keeper.ctx, keeper.cancel = context.WithCancel(context.Background())
	t.Cleanup(func() {
		cancel()
		keeper.end()
		ck.emptied(t)
	})
	svc, err := runtime.StartService(ctx, runtime.ServiceOptions{
		Credentials: creds, Boot: runtimeBoot, Keeper: keeper, Command: []string{"/bin/sh", "-c", holdRunner},
		Host: runtime.NewHostClient(), Count: count.New(int64(locusroles.Runtime.Memory.Answering)),
		IdleTTL: 15 * time.Minute, WatchdogGrace: 5 * time.Second, ReleaseGraceMs: 2000,
		Nonces: everyNonce{}, Log: log,
	})
	if err != nil {
		t.Fatalf("the service did not start on the keeper: %v", err)
	}
	var fail atomic.Value
	fail.Store("")
	handler := svc.Handler()
	wrapped := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch fail.Swap("") {
		case "writer":
			w = panickingWriter{w}
		case "reader":
			r.Body = panickingBody{r.Body}
		}
		handler.ServeHTTP(w, r)
	})
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	srv := listener.NewServer(wrapped, stdlog.New(logLines{log}, "", 0))
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })
	url := "http://" + ln.Addr().String()
	var nonces atomic.Int64
	call := func(callback string, args any) (int, string, error) {
		body, err := wirejson.Write(workerwire.RequestBody(callback, args))
		if err != nil {
			t.Fatal(err)
		}
		nonce := "n_root_" + strings.Repeat("x", int(nonces.Add(1)))
		req, _ := http.NewRequest(http.MethodPost, url+workerwire.WorkerRoute(callback), bytes.NewReader(body))
		req.Header.Set(workerwire.AuthHeader, runtimetest.SignRequest(t, key, runtimeService, runtimeBoot, time.Now().UnixMilli(), nonce, body))
		client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}, Timeout: 60 * time.Second}
		resp, err := client.Do(req)
		if err != nil {
			return 0, "", err
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(b), nil
	}
	attempt := host.Attempt(runtimetest.AttemptOptions{Service: runtimeService, Boot: runtimeBoot, AthanorID: "ath_a"})
	start := map[string]any{"assignment": attempt.Assignment.Token, "input": string(attempt.Input),
		"sealed_keys": runtimetest.SealedKeys(t, key, attempt)}

	fail.Store("writer")
	if status, answer, err := call("start", start); err == nil {
		t.Fatalf("the start whose handler failed was answered %d %s", status, answer)
	}
	fail.Store("reader")
	if status, answer, err := call("status", map[string]any{}); err == nil {
		t.Fatalf("the status whose handler failed was answered %d %s", status, answer)
	}
	status, answer, err := call("status", map[string]any{})
	if err != nil || status != 200 || !strings.Contains(answer, `"attempts":["`+attempt.Assignment.Attempt+`"]`) {
		t.Fatalf("the next status was answered %d %s, %v", status, answer, err)
	}
	if status, answer, err := call("kill", map[string]any{"execution_id": attempt.Assignment.ExecutionID}); err != nil || status != 200 || answer != `{"v":4,"ok":true}` {
		t.Fatalf("the kill was answered %d %s, %v", status, answer, err)
	}
	deadline := time.Now().Add(60 * time.Second)
	for len(host.Requests("runner_exited")) == 0 {
		if time.Now().After(deadline) {
			t.Fatalf("the killed runner was never reported; the log: %v", log.lines)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the host's record
	}
	report := host.Requests("runner_exited")[0].Args
	if attempts, _ := report["attempts"].([]any); len(attempts) != 1 || attempts[0] != attempt.Assignment.Attempt {
		t.Fatalf("the report names %v", report)
	}
	log.mu.Lock()
	defer log.mu.Unlock()
	panics := 0
	for _, line := range log.lines {
		if strings.Contains(line, "panic serving") {
			panics++
		}
	}
	if panics != 2 {
		t.Fatalf("logged %d panics: %v", panics, log.lines)
	}
}
