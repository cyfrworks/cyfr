// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"context"
	"fmt"
	"net"
	"os"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// The pool on the real keeper client, the keeper's end of its channel
// spoken by the test: when the client tells the pool a runner's exit is
// what the pool acts on.

// A runner whose relay never attached, its exit reported by the keeper and
// its release never sent (the keeper holds it while a group it cannot
// remove stays): the pool hears the exit as the keeper reports it, taints
// the runner, gives the next take another, and says the runner unretired at
// its retirement bound.
func TestARunnerExitedBeforeItsRelayAttachedIsTaintedThoughItsReleaseNeverComes(t *testing.T) {
	const bound = 2 * time.Second
	const exitedPID = 1001
	fds, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM|syscall.SOCK_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	conn := func(fd int) net.Conn {
		f := os.NewFile(uintptr(fd), "channel")
		defer f.Close()
		c, err := net.FileConn(f)
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	keeperEnd, channel := conn(fds[0]), conn(fds[1])
	dir, err := os.MkdirTemp("", "rt-client-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	log := &testLog{}
	c, err := keeperclient.New(channel, dir, log)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close(); keeperEnd.Close() })

	// The keeper: every spawn made and exited at once, none released.
	exited := make(chan time.Time, 16)
	go func() {
		lines := bufio.NewReader(keeperEnd)
		spawns := 0
		for {
			line, err := lines.ReadBytes('\n')
			if err != nil {
				return
			}
			req, perr := protocol.ParseRequest(line[:len(line)-1])
			if perr != nil {
				continue
			}
			var replies []any
			switch req.Type {
			case protocol.TypePool:
				replies = []any{protocol.NewPoolReply(req.ID, req.Pool, 4, 4, 0)}
			case protocol.TypePlace:
				replies = []any{protocol.NewPlaced(req.ID, 1<<30)}
			case protocol.TypeAssign:
				replies = []any{protocol.NewAssigned(req.ID)}
			case protocol.TypeSpawn:
				spawns++
				id := fmt.Sprintf("%032x", spawns)
				code := 3
				replies = []any{protocol.NewSpawned(req.ID, id, 30000+spawns, exitedPID-1+spawns),
					protocol.NewExited(id, &code, nil, nil)}
			}
			for _, r := range replies {
				b, err := protocol.Encode(r)
				if err != nil {
					continue
				}
				if _, err := keeperEnd.Write(b); err != nil {
					return
				}
			}
			if req.Type == protocol.TypeSpawn {
				exited <- time.Now()
			}
		}
	}()

	events := make(chan PoolEvent, 256)
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	p, err := StartPool(ctx, PoolOptions{ServiceID: testService, Boot: testBoot, Keeper: Keepers(c),
		Command: []string{"/bin/true"}, Owner: func(e PoolEvent) {
			select {
			case events <- e:
			default:
			}
		},
		Relay:         RelayOptions{Count: count.New(1 << 20)},
		WatchdogGrace: time.Second, IdleTTL: time.Minute, Log: log, retireBound: bound})
	if err != nil {
		t.Fatal(err)
	}
	var exitAt time.Time
	select {
	case exitAt = <-exited:
	case <-time.After(10 * time.Second):
		t.Fatal("the pool's first runner was not spawned")
	}
	poll := func(what string, within time.Duration, done func() bool) time.Time {
		for until := time.Now().Add(within); !done(); {
			if time.Now().After(until) {
				t.Fatalf("%s: the pool counts %v; the log: %q", what, p.Status(testHome).Runners, log.all())
			}
			time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the pool's counts and its log
		}
		return time.Now()
	}
	tainted := poll("the runner whose exit the keeper reported is not tainted", 10*time.Second, func() bool {
		return p.Status(testHome).Runners["tainted"] >= 1
	})
	if n := p.Status(testHome).Runners["fresh"]; n != 0 {
		t.Fatalf("the pool counts %d runner fresh, its only runner exited", n)
	}

	p.Take(Take{Athanor: testHome + "/ath_exited", ExecutionID: "exe_exited", Deadline: time.Now().Add(30 * time.Second), Label: 1})
	var taken PoolEvent
	for taken.Kind != PoolTaken {
		select {
		case e := <-events:
			if e.Kind == PoolTaken && e.Label == 1 {
				taken = e
			}
		case <-time.After(10 * time.Second):
			t.Fatal("the take was not answered")
		}
	}
	if taken.Err == nil && taken.Runner != nil && taken.Runner.Info().PID == exitedPID {
		t.Fatalf("the take was given the runner the keeper reported exited %v after its exit", time.Since(exitAt))
	}

	said := poll("the pool did not say its runner unretired", bound+10*time.Second, func() bool {
		return log.has("was not retired by its keeper within the retirement bound")
	})
	if took := said.Sub(tainted); took < bound-time.Second {
		t.Fatalf("the pool said its runner unretired %v after its taint, before its bound of %v", took, bound)
	}
}
