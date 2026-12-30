// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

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
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/builds"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/listener"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// The builds service on the keeper's own server: a build's place, its
// spawn and their end on the real keeper, and a handler's panic.

// everyNonce is a nonce table that has seen none: each request here is
// signed afresh.
type everyNonce struct{}

func (everyNonce) Fresh(string, string, int64) bool { return true }

// recordingKeeper is the role's keeper, the places and spawns it was
// asked for kept.
type recordingKeeper struct {
	builds.Keeper
	mu     sync.Mutex
	places []protocol.Request
	spawns []protocol.Request
}

func (k *recordingKeeper) Place(ctx context.Context, req protocol.Request) (builds.Placed, error) {
	k.mu.Lock()
	k.places = append(k.places, req)
	k.mu.Unlock()
	return k.Keeper.Place(ctx, req)
}

func (k *recordingKeeper) Spawn(req protocol.Request) (builds.Spawn, error) {
	k.mu.Lock()
	k.spawns = append(k.spawns, req)
	k.mu.Unlock()
	return k.Keeper.Spawn(req)
}

func (k *recordingKeeper) asked() ([]protocol.Request, []protocol.Request) {
	k.mu.Lock()
	defer k.mu.Unlock()
	return append([]protocol.Request(nil), k.places...), append([]protocol.Request(nil), k.spawns...)
}

// buildsServiceOn is the builds service on the keeper ck, its handler
// wrapped as wrap says, on a loopback listener of the test's: its address, the
// key aHome's requests are signed with and the keeper it asks. node and npm stand on the
// service's PATH as stubs, for the toolchain's check alone, which runs no
// child: the keeper's reaper takes every child of this process.
func buildsServiceOn(t *testing.T, ck *clientKeeper, wrap func(http.Handler) http.Handler) (string, macenvelope.Key, *recordingKeeper) {
	t.Helper()
	stubs := t.TempDir()
	for _, name := range []string{"node", "npm"} {
		if err := os.WriteFile(filepath.Join(stubs, name), []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", stubs)
	key := aHomesRole(t, ck, locusroles.Builds.Name)
	k := &recordingKeeper{Keeper: builds.Keepers(ck.client)}
	svc, err := builds.NewService(t.Context(), builds.ServiceOptions{
		Keys: homekeys.New(k, ""), TimeoutMs: 120_000, Cap: 2, Keeper: k, Log: &runtimeLog{},
		Count:  count.New(int64(*locusroles.Builds.Memory.Answering)),
		Nonces: everyNonce{},
	})
	if err != nil {
		t.Fatal(err)
	}
	var h http.Handler = svc.Handler()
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
	return ln.Addr().String(), key, k
}

// tinctureBuild posts a tincture build of aHome's athanor's, its sources files,
// and answers its status and every line of its answer, read to its end.
func tinctureBuild(t *testing.T, addr string, key macenvelope.Key, athanor string, files ...string) (int, []string) {
	t.Helper()
	sources := []map[string]string{}
	for i := 0; i+1 < len(files); i += 2 {
		sources = append(sources, map[string]string{"path": files[i], "base64": base64.StdEncoding.EncodeToString([]byte(files[i+1]))})
	}
	body, _ := json.Marshal(map[string]any{"version": builderprotocol.Version, "athanor_id": athanor, "language": "javascript",
		"target_type": "tincture", "resolve": false, "deadline": time.Now().Add(time.Minute).UnixMilli(), "sources": sources})
	e := macenvelope.Envelope{Prefix: builderprotocol.Label, Kind: "request",
		Fields: []macenvelope.Field{{Name: "home", Type: macenvelope.String}, {Name: "ts", Type: macenvelope.Integer}, {Name: "nonce", Type: macenvelope.String}}}
	header, err := e.Header(key, macenvelope.Message{"home": aHome, "ts": uint64(time.Now().UnixMilli()), "nonce": fmt.Sprintf("n_%d", time.Now().UnixNano())}, body)
	if err != nil {
		t.Fatal(err)
	}
	req, _ := http.NewRequest(http.MethodPost, "http://"+addr+builderprotocol.BuildRoute, strings.NewReader(string(body)))
	req.Header.Set(macenvelope.AuthHeader, header)
	client := &http.Client{Transport: &http.Transport{DisableKeepAlives: true}, Timeout: 2 * time.Minute}
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil
	}
	defer resp.Body.Close()
	var lines []string
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(nil, builderprotocol.MaxLineSize)
	for sc.Scan() {
		lines = append(lines, sc.Text())
	}
	return resp.StatusCode, lines
}

var tincture = []string{"package.json", `{"name":"t"}`, "package-lock.json", "{}"}

// A build's place is made for its athanor, of its home, before the build is prepared,
// named by its spawn in the build pool, and freed once the build is gone;
// one whose sources make no build has its place made and dropped, nothing
// spawned (plan 17.5).
func TestABuildsPlaceIsMadeBeforeItIsPreparedNamedByItsSpawnAndFreed(t *testing.T) {
	ck := buildsKeeper(t)
	addr, key, k := buildsServiceOn(t, ck, nil)
	status, lines := tinctureBuild(t, addr, key, "ath_root", tincture...)
	if status != 200 || len(lines) == 0 || !strings.Contains(lines[len(lines)-1], `"type":"refusal"`) && !strings.Contains(lines[len(lines)-1], `"type":"result"`) {
		t.Fatalf("the build was answered %d %q", status, lines)
	}
	places, spawns := k.asked()
	if len(places) != 1 || places[0].Athanor != aHome+"/ath_root" || places[0].Kind != protocol.KindBuild ||
		len(spawns) != 1 || spawns[0].Place != places[0].ID || spawns[0].Pool != builds.Pool {
		t.Fatalf("placed %+v, spawned %+v", places, spawns)
	}
	if status, lines := tinctureBuild(t, addr, key, "ath_root", "package.json", "{}"); status != 400 || len(lines) != 1 {
		t.Fatalf("sources that make no build were answered %d %q", status, lines)
	}
	if places, spawns := k.asked(); len(places) != 2 || len(spawns) != 1 {
		t.Fatalf("placed %d, spawned %d", len(places), len(spawns))
	}
	ck.emptied(t)
}

// buildsPanickingWriter fails its handler on its third write.
type buildsPanickingWriter struct {
	http.ResponseWriter
	writes *atomic.Int32
}

func (p buildsPanickingWriter) Write(b []byte) (int, error) {
	if p.writes.Add(1) == 3 {
		panic("a handler failed as it wrote")
	}
	return p.ResponseWriter.Write(b)
}

func (p buildsPanickingWriter) Unwrap() http.ResponseWriter { return p.ResponseWriter }

// A handler's panic mid-stream fails its request alone: its build is
// released on the keeper and gone, and the next build is answered
// (plan 17.5).
func TestABuildHandlersPanicMidStreamFailsItsRequestAloneUnderTheKeeper(t *testing.T) {
	ck := buildsKeeper(t)
	var writes atomic.Int32
	addr, key, _ := buildsServiceOn(t, ck, func(h http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			h.ServeHTTP(buildsPanickingWriter{w, &writes}, r)
		})
	})
	_, lines := tinctureBuild(t, addr, key, "ath_panics", tincture...)
	for _, l := range lines {
		if strings.Contains(l, `"type":"result"`) || strings.Contains(l, `"type":"refusal"`) {
			t.Fatalf("the failed request read a terminal line: %s", l)
		}
	}
	writes.Store(-1000)
	if status, lines := tinctureBuild(t, addr, key, "ath_next", tincture...); status != 200 || len(lines) == 0 {
		t.Fatalf("the next build was answered %d %q", status, lines)
	}
	ck.emptied(t)
}
