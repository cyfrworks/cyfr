// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package serve

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/builds"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/pool"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/builderprotocol"
)

// A build's run on the keeper's own server, through the role's own client:
// the plan Prepare made of a Rust request, its sources at the wire's bound
// with the template and a reagent's WIT, run by the real component script.
// This container has no cargo, so the script extracts its archive from its
// standard input, which only an ended stdin lets it finish, and then ends
// 127, saying so on its standard error.

// buildsKeeper is a keeper serving a Go role's client whose role and pool
// are the image's builds role's (Dockerfile.locus's `--role
// builds:…:4100:build` and `--pool build:…:routed`): its pool routed behind
// the stand-in guard, and its role one that places builds.
func buildsKeeper(t *testing.T) *clientKeeper {
	t.Helper()
	return clientKeeperOf(t, newKeeperOfPool(t, builds.Pool, pool.ReachRouted).withMemory(t))
}

// largestRustPlan is a reagent's plan whose sources total the wire's
// 1,048,576 bytes, prepared where stub cargo and rustc stand on the role's
// PATH for the toolchain's check alone: no stub reaches the build. It is
// made before the test's keeper: the keeper's reaper, which its fixture
// runs to the test's end, takes every child of this process, and a probe
// of the toolchain it took first would find none to wait for.
func largestRustPlan(t *testing.T) *builds.Plan {
	t.Helper()
	stubs := t.TempDir()
	libdir := t.TempDir()
	for name, body := range map[string]string{"cargo": "exit 0\n", "rustc": "echo " + libdir + "\n"} {
		if err := os.WriteFile(filepath.Join(stubs, name), []byte("#!/bin/sh\n"+body), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	path := os.Getenv("PATH")
	t.Setenv("PATH", stubs)
	defer os.Setenv("PATH", path)
	lib := "pub fn f() {}\n"
	req := builderprotocol.Request{AthanorID: "ath_builds", Language: "rust", TargetType: "reagent", Deadline: "0",
		Sources: []builderprotocol.Source{{Path: "src/lib.rs", Bytes: []byte(lib)},
			{Path: "src/filler.txt", Bytes: make([]byte, builderprotocol.MaxSourceBytes-len(lib))}}}
	plan, err := builds.Prepare(context.Background(), req, builds.Options{})
	if err != nil {
		t.Fatal(err)
	}
	return plan
}

// timedKeeper times each stdin frame's write of the spawns it makes.
type timedKeeper struct {
	builds.Keeper
	mu     sync.Mutex
	writes []time.Duration
	bytes  int
	ends   int
}

func (k *timedKeeper) Spawn(req protocol.Request) (builds.Spawn, error) {
	sp, err := k.Keeper.Spawn(req)
	if err != nil {
		return nil, err
	}
	return &timedSpawn{Spawn: sp, k: k}, nil
}

type timedSpawn struct {
	builds.Spawn
	k *timedKeeper
}

func (s *timedSpawn) Write(ctx context.Context, stream byte, data []byte) error {
	start := time.Now()
	err := s.Spawn.Write(ctx, stream, data)
	if err == nil && stream == frame.StreamStdin {
		s.k.mu.Lock()
		s.k.writes = append(s.k.writes, time.Since(start))
		s.k.bytes += len(data)
		s.k.mu.Unlock()
	}
	return err
}

func (s *timedSpawn) EndStdin(ctx context.Context) error {
	err := s.Spawn.EndStdin(ctx)
	if err == nil {
		s.k.mu.Lock()
		s.k.ends++
		s.k.mu.Unlock()
	}
	return err
}

// runBuild places plan's build for its athanor and runs it, answering its
// error and the progress lines it said.
func runBuild(t *testing.T, ctx context.Context, k builds.Keeper, plan *builds.Plan, deadline time.Duration) (error, []string) {
	t.Helper()
	log := &handleLog{}
	place, placed, err := builds.Place(context.Background(), k, "ath_builds", log)
	if err != nil {
		t.Fatalf("the build's place: %v", err)
	}
	var mu sync.Mutex
	var said []string
	_, err = builds.Run(ctx, k, plan, builds.RunOptions{Place: place, MemoryBytes: placed.MemoryBytes,
		Deadline: time.Now().Add(deadline), BudgetMs: uint64(deadline.Milliseconds()), Cap: 2, Log: log,
		Hand: func(line []byte) error {
			mu.Lock()
			defer mu.Unlock()
			if strings.Contains(string(line), `"type":"progress"`) {
				said = append(said, string(line))
			}
			return nil
		}})
	return err, said
}

// PB2, and a build's stdin, log and exit on the keeper's own server: two
// builds at once, the builds' cap, each of the largest source archive at a
// build's one processor, twenty runs. Every stdin frame is written within
// the client's 5 s write bound and the stdin ended, which the script's tar
// needs to finish; each build answers its exit, 127, with its log's line
// saying why. The slowest frame, the median and the 99th percentile are
// printed (plan §17.8).
func TestABuildsStdinIsWrittenWithinItsBoundAtTheBuildsCap(t *testing.T) {
	plan := largestRustPlan(t)
	ck := buildsKeeper(t)
	k := &timedKeeper{Keeper: builds.Keepers(ck.client)}
	const runs, cap = 20, 2
	var slowest []time.Duration
	for run := range runs {
		before := len(k.writes)
		var wg sync.WaitGroup
		errs := make([]error, cap)
		saids := make([][]string, cap)
		for i := range cap {
			wg.Add(1)
			go func() {
				defer wg.Done()
				errs[i], saids[i] = runBuild(t, context.Background(), k, plan, 2*time.Minute)
			}()
		}
		wg.Wait()
		for i, err := range errs {
			var r *builds.Refused
			line, _ := builderprotocol.EncodeRefusal(builderprotocol.FailedStatus(127))
			got := ""
			if errors.As(err, &r) {
				b, _ := builderprotocol.EncodeRefusal(r.Refusal)
				got = string(b)
			}
			if got != string(line) || !slices.ContainsFunc(saids[i], func(s string) bool { return strings.Contains(s, "cargo") }) {
				t.Fatalf("run %d, build %d: %v (%s), said %q", run, i, err, got, saids[i])
			}
		}
		k.mu.Lock()
		this := slices.Clone(k.writes[before:])
		k.mu.Unlock()
		slices.Sort(this)
		slowest = append(slowest, this[len(this)-1])
	}
	k.mu.Lock()
	all := slices.Clone(k.writes)
	ends, written := k.ends, k.bytes
	k.mu.Unlock()
	slices.Sort(all)
	// Each build's whole archive, its sources and more, went in frames of
	// at most one frame's bytes, and each build's stdin was ended.
	if written/(runs*cap) < builderprotocol.MaxSourceBytes || len(all) < runs*cap*(builderprotocol.MaxSourceBytes/frame.MaxPayload) || ends != runs*cap {
		t.Fatalf("%d stdin bytes in %d frames, %d ends of %d", written, len(all), ends, runs*cap)
	}
	slices.Sort(slowest)
	t.Logf("PB2: %d builds, %d stdin frames; slowest %v, median %v, 99th percentile %v; each run's slowest from %v to %v",
		runs*cap, len(all), all[len(all)-1], all[len(all)/2], all[len(all)*99/100], slowest[0], slowest[len(slowest)-1])
	if all[len(all)-1] >= time.Second {
		t.Errorf("PB2: a stdin frame took %v, past 1 s: the plan's §17.8 stops here for a ruling", all[len(all)-1])
	}
}

// A build whose client leaves, or whose deadline passes, is released with
// no grace and answered only at the keeper's released: nothing for the
// client gone, timeout naming its budget for the deadline.
func TestABuildCancelledOrPastItsDeadlineIsReleasedAndAnsweredAtItsRelease(t *testing.T) {
	plan := largestRustPlan(t)
	ck := buildsKeeper(t)
	k := builds.Keepers(ck.client)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err, _ := runBuild(t, ctx, k, plan, time.Minute); !errors.As(err, new(*builds.Unanswered)) {
		t.Fatalf("a client gone: %v", err)
	}
	err, _ := runBuild(t, context.Background(), k, plan, time.Millisecond)
	var r *builds.Refused
	want, _ := builderprotocol.EncodeRefusal(builderprotocol.Timeout(1))
	if !errors.As(err, &r) {
		t.Fatalf("past its deadline: %v", err)
	}
	if got, _ := builderprotocol.EncodeRefusal(r.Refusal); string(got) != string(want) {
		t.Fatalf("past its deadline: %s", got)
	}
	// Both were released: the pool holds none of them.
	ck.s.mu.Lock()
	live := len(ck.s.spawns)
	ck.s.mu.Unlock()
	if live != 0 {
		t.Fatalf("%d spawns live after both answered", live)
	}
}
