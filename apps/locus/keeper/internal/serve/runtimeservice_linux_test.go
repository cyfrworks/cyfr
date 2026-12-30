// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package serve

import (
	"context"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/runtime"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The runtime service whole on the keeper's own server, its runners shell
// scripts in the keeper's runner pool: a home the keeper knows by its file is
// welcomed under the key of that file by the Locus the public file names, runs
// here and is told its runner's end; one the keeper does not know is refused;
// and once its file is taken away its stream is over and its runner is ended,
// while another home's goes on.
func TestTheRuntimeServesTheHomesTheKeeperKnowsUntilTheirFilesAreGone(t *testing.T) {
	ck := runtimeKeeper(t, 64<<30)
	folder := locushomes.Folder(filepath.Join(t.TempDir(), "locus"))
	mine, other := runtimetest.Start(t), runtimetest.Start(t)
	mine.Known(folder)
	other.Known(folder)
	id, err := folder.Identity()
	if err != nil {
		t.Fatal(err)
	}
	ck.s.mu.Lock()
	ck.s.cfg.Locus, ck.s.locus, ck.c.role.spec.Homes = folder, id, true
	// A home's key is made for the role by its name.
	ck.c.role.spec.Name = locusroles.Runtime.Name
	ck.s.mu.Unlock()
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
		ServiceID: runtimeService, Boot: runtimeBoot, Keeper: keeper, Command: []string{"/bin/sh", "-c", holdRunner},
		Count:   count.Shared(int64(locusroles.Runtime.Memory.Answering), int64(*locusroles.Runtime.Memory.AnsweringShare)),
		IdleTTL: 15 * time.Minute, WatchdogGrace: 5 * time.Second, ReleaseGraceMs: 2000, Log: log,
	})
	if err != nil {
		t.Fatalf("the service did not start on the keeper: %v", err)
	}
	homes, err := runtime.NewHomes(ctx, svc, keeper, log)
	if err != nil {
		t.Fatalf("the keeper did not say who this Locus is: %v", err)
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = homes.Serve(ln) }()
	t.Cleanup(func() { _ = ln.Close() })
	dial := func(home *runtimetest.Host) (*stream.Stream, error) {
		text, err := os.ReadFile(folder.Public())
		if err != nil {
			t.Fatal(err)
		}
		known, err := locushomes.ReadPublic(text)
		if err != nil {
			t.Fatal(err)
		}
		_, s, err := home.Dial(ln.Addr().String(), known, home.Key(runtimeService))
		return s, err
	}
	call := func(s *stream.Stream, callback string, args any) string {
		t.Helper()
		body, err := wirejson.Write(workerwire.RequestBody(callback, args))
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
		defer cancel()
		reply, err := s.Ask(ctx, callback, "", body)
		if err != nil {
			t.Fatalf("%s: %v", callback, err)
		}
		answer, err := io.ReadAll(reply.Body)
		if err != nil || reply.Status != 200 {
			t.Fatalf("%s was answered %d %s, %v", callback, reply.Status, answer, err)
		}
		return string(answer)
	}
	streams := map[*runtimetest.Host]*stream.Stream{}
	for _, home := range []*runtimetest.Host{mine, other} {
		s, err := dial(home)
		if err != nil {
			t.Fatalf("a home the keeper knows was not welcomed: %v", err)
		}
		streams[home] = s
		a := home.Attempt(runtimetest.AttemptOptions{Service: runtimeService, Boot: runtimeBoot})
		if answer := call(s, "start", map[string]any{"assignment": a.Assignment.Token, "input": string(a.Input),
			"sealed_keys": runtimetest.SealedKeys(t, home.Key(runtimeService), a)}); answer != `{"v":5,"ok":true}` {
			t.Fatalf("the start was answered %s", answer)
		}
		if answer := call(s, "status", map[string]any{}); !strings.Contains(answer, `"attempts":["`+a.Assignment.Attempt+`"]`) {
			t.Fatalf("the status was answered %s", answer)
		}
	}
	if _, err := dial(runtimetest.Start(t)); err == nil || err.Error() != (stream.Refused{Why: locusstream.UnknownHome}).Error() {
		t.Fatalf("a home the keeper does not know: %v", err)
	}

	began := time.Now()
	mine.Forgotten(folder)
	select {
	case <-streams[mine].Over():
	case <-time.After(60 * time.Second):
		t.Fatal("the stream of a home whose file is gone goes on")
	}
	t.Logf("its stream was over %v after its file was gone", time.Since(began))
	if _, err := dial(mine); err == nil || err.Error() != (stream.Refused{Why: locusstream.UnknownHome}).Error() {
		t.Fatalf("a home whose file is gone: %v", err)
	}
	// Its runner's place goes with it, and the other home's stays.
	busy := func() (n int) {
		ck.s.mu.Lock()
		defer ck.s.mu.Unlock()
		for _, p := range ck.c.places {
			if strings.HasPrefix(p.whose.Athanor, mine.Home+"/") {
				n++
			}
		}
		return n
	}
	for until := time.Now().Add(60 * time.Second); busy() > 0; {
		if time.Now().After(until) {
			t.Fatalf("the keeper still holds what the home ran; the log: %v", log)
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the keeper's own account
	}
	if answer := call(streams[other], "status", map[string]any{}); !strings.Contains(answer, `"busy":1`) {
		t.Fatalf("the other home's status is %s", answer)
	}
}
