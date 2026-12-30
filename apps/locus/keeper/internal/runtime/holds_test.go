// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The race detector has what is allocated hold more than it does.

//go:build directlaunch && !race

package runtime

import (
	goruntime "runtime"
	"testing"
	"time"
)

// A kill, and a question that waits for its room, hold no more than each is charged for,
// their goroutines among it, as long as they may be and with all but the last of each there.
func TestAQuestionHoldsNoMoreThanItIsChargedFor(t *testing.T) {
	holds := func() int64 {
		goruntime.GC()
		goruntime.GC()
		var m goruntime.MemStats
		goruntime.ReadMemStats(&m)
		return int64(m.HeapAlloc + m.StackInuse)
	}
	for what, c := range map[string]struct {
		op      string
		n, held int
	}{"kill": {"kill", maxKill, killHolds}, "status": {"status", 2048, waitHolds}} {
		r := startService(t)
		q := r.quietHome()
		shared := r.svc.shared
		if _, ok := shared.asks.take(t.Context(), q.host.Home, shared.asks.share, nil); !ok {
			t.Fatal("no room")
		}
		places := map[string]*places{"kill": shared.kills, "status": shared.waits}[what]
		// More than a home may have, so that what else the process does counts for little.
		const many = 300
		places.mu.Lock()
		places.share, places.bound = int64(many*c.held), int64(4*many*c.held)
		places.mu.Unlock()
		q.asks(c.op, c.n, make([]byte, c.n-1))
		r.waitUntil("the first", func() bool { return places.all() == int64(c.held) })
		time.Sleep(100 * time.Millisecond) // sleep-ok: what came of it is taken in
		before := holds()
		for range many - 1 {
			q.asks(c.op, c.n, make([]byte, c.n-1))
		}
		r.waitUntil("all of them", func() bool { return places.all() == places.share })
		time.Sleep(300 * time.Millisecond) // sleep-ok: what came of them is taken in
		each := (holds() - before) / (many - 1)
		t.Logf("each %s of %d holds %d bytes", what, many, each)
		if each > int64(c.held) {
			t.Errorf("a %s holds %d bytes, and is charged for %d", what, each, c.held)
		}
	}
}
