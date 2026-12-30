// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package backends

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	stdlog "log"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/backends/backendstest"
	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/listener"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

func TestWithdrawingANonceReleasesItsExpiryRecord(t *testing.T) {
	cache := newNonces()
	const now = int64(1_789_305_250_000)
	owner := lb.Owner{Athanor: "ath_a", Server: "mcp_a", Generation: 1, Epoch: 1}
	admit := func(at int64, name string, ts int64) (*nonceRec, string) {
		t.Helper()
		_, record, code := cache.admit(at, func(int64) (lb.Invoke, string) {
			return lb.Invoke{Owner: owner, Nonce: name, Ts: uint64(ts)}, ""
		})
		return record, code
	}
	claim := func(at int64, name string, ts int64) *nonceRec {
		t.Helper()
		record, code := admit(at, name, ts)
		if code != "" {
			t.Fatalf("claim %q answered %q", name, code)
		}
		return record
	}

	first := claim(now, "first", now)
	withdrawn := claim(now, "withdrawn", now+1)
	claim(now, "last", now+2)
	cache.withdraw(withdrawn)
	if got := cache.ends.Len(); got != 2 {
		t.Fatalf("expiry queue holds %d records for two live claims", got)
	}

	claim(now, "withdrawn", now+3)
	cache.withdraw(withdrawn)
	if _, code := admit(now, "withdrawn", now); code != "replay" {
		t.Fatalf("a stale withdrawal allowed a second claim, answered %q", code)
	}

	later := now + lb.NonceWindowMs + 1
	claim(later, "first", later)
	cache.withdraw(first)
	if _, code := admit(later, "first", later); code != "replay" {
		t.Fatalf("withdrawal after expiry affected a newer claim, answered %q", code)
	}
	if _, code := admit(later, "last", later); code != "replay" {
		t.Fatalf("another live claim answered %q", code)
	}
	if got := cache.ends.Len(); got != 3 {
		t.Fatalf("expiry queue holds %d records for three live claims", got)
	}
}

// edgeClock is a clock at a fixed instant that, once stepping, moves one
// millisecond on at each reading: a request whose readings straddle a
// millisecond's end, as readings of the machine's clock may.
type edgeClock struct {
	mu       sync.Mutex
	now      int64
	stepping bool
}

func (c *edgeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	at := c.now
	if c.stepping {
		c.now++
	}
	return time.UnixMilli(at)
}

func (c *edgeClock) AfterFunc(time.Duration, func()) Timer { return &testTimer{c: newTestClock(0)} }

// A close sent again at its window's last millisecond is replay, however
// the clock moves while the service judges it: its header's window and its
// nonce are judged at one instant.
func TestAReplayAtTheWindowsLastMillisecondIsReplayWhateverTheClockReads(t *testing.T) {
	for _, stepping := range []bool{false, true} {
		t.Run(fmt.Sprintf("stepping=%v", stepping), func(t *testing.T) {
			v := loadVectors(t)
			root, _ := macenvelope.DecodeRoot(v.KeyHex)
			const ts = int64(1_789_305_250_000)
			clock := &edgeClock{now: ts}
			boot := "bb_" + strings.Repeat("ab", 16)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			homes := newTestHomes()
			homes.knows(vectorHome, v.KeyHex)
			svc := New(ctx, Options{Keys: homes.keys(), Boot: boot, Keeper: newScriptKeeper(t, nil, nil, nil, 0), Clock: clock,
				Count: count.New(int64(*locusroles.Backends.Memory.Answering)), Unread: *locusroles.Backends.Memory.Unread, Log: testLog{t}})
			ln, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			srv := listener.NewServer(svc, stdlog.New(io.Discard, "", 0))
			go func() { _ = srv.Serve(listener.Accepting(ln)) }()
			defer srv.Close()
			c := &backendstest.Client{Home: vectorHome, Root: root, Base: "http://" + ln.Addr().String(), G: 3, Boot: boot, Now: func() int64 { return ts }}
			o := c.Owner("ath_a", "mcp_a", 1)
			header, body := c.Signed(t, o, map[string]any{"program": "fetch", "key": "k", "mode": "run",
				"lifetime": "lt_" + strings.Repeat("0", 32) + "_" + strings.Repeat("1", 32)})
			if a := c.Post(t, lb.CloseRoute, header, body); a.Status != 200 {
				t.Fatalf("the first close: %s", a.Raw)
			}
			clock.mu.Lock()
			clock.now, clock.stepping = ts+lb.WindowMs, stepping
			clock.mu.Unlock()
			if a := c.Post(t, lb.CloseRoute, header, body); a.Code() != "replay" {
				t.Fatalf("the same close at its window's last millisecond answered %d %s", a.Status, a.Raw)
			}
		})
	}
}

// Of two requests carrying one nonce together, exactly one is answered,
// whatever the clock does before the first's body comes: the second, sent
// whole while the first waits for its body, meets the first's claim.
func TestOfTwoRequestsCarryingOneNonceTogetherExactlyOneIsAnswered(t *testing.T) {
	r := newOwnerRig(t, given{})
	o := r.c.Owner("ath_a", "mcp_a", 1)
	r.sync(t, o, 600_000, program("scratch", nil))
	header, body := r.c.Signed(t, o, map[string]any{"program": "fetch", "key": "k", "mode": "run", "lifetime": r.c.Lifetime(1)})
	text, _ := json.Marshal(string(body))
	st := step{Route: "close", Headers: [][2]string{{macenvelope.AuthHeader, header}}, Body: text}
	r.clock.Advance(ms(lb.WindowMs)) // the header's last millisecond
	for len(r.reading) > 0 {
		<-r.reading
	}
	held := make(chan struct{})
	first := make(chan result, 1)
	go func() { first <- r.send(st, held, nil) }()
	select {
	case <-r.reading:
	case <-time.After(5 * time.Second):
		t.Fatal("the first request's body was never asked for")
	}
	second := r.send(st, nil, nil)
	r.clock.Advance(time.Millisecond)
	close(held)
	answered := 0
	for _, res := range []result{<-first, second} {
		if res.status == 200 {
			answered++
		}
	}
	if answered != 1 {
		t.Fatalf("%d of two requests carrying one nonce were answered", answered)
	}
}
