// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// Two bounds of N3b's fetches that no test held on either side (the N3b
// reviews' K6 and K11).

// CYFR's refusal of an attached fetch is counted until the relay has
// written it to the runner, as Elixir's poster holds it until written
// (K6): counted while the relay is in its write.
func TestAnAttachedFetchsRefusalIsCountedUntilTheRelayHasWrittenIt(t *testing.T) {
	r := newFetchRig(t)
	refusal := []byte(`{"v":3,"error":"destination_mismatch"}`)
	r.host.Answer("attached_fetch", runtimetest.Sealed(refusal))
	counted, re := heldWhile(t, r, 1, func() uint64 { return r.attached("call_refused", "GET", "https://api.test/x", nil, nil) })
	if got := r.read(re, true); got.end != "refused" || got.refusal == nil {
		t.Fatalf("ended %q with %+v", got.end, got.refusal)
	}
	if want := int64(runnerwire.RefusalHeld(workerauth.SealedBytes(len(refusal)))); counted != want {
		t.Fatalf("the refusal's write was counted %d; it holds %d", counted, want)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// A relay keeps at most maxPins pins no fetch has named yet: past it, the
// one that expires first is forgotten, and a fetch naming it closes the
// channel unknown_pin, connecting nowhere; the others still serve (K11).
func TestPastItsBoundAPinNoFetchNamedIsForgottenTheFirstToExpireFirst(t *testing.T) {
	r := newFetchRig(t)
	up := serveUpstream(t, reached)
	first := r.pin(up.url("/first"), "fetch", "")
	r.host.Pins(map[string]string{"api.test": "127.0.0.1"}, 2*time.Minute)
	var rest []string
	for i := 0; i < maxPins; i++ {
		rest = append(rest, r.pin(up.url("/rest"), "fetch", ""))
	}
	if got := r.read(r.fetch(rest[0], "GET", "/rest", nil, nil), true); got.end != "" || string(got.body) != "reached /rest" {
		t.Fatalf("a pin kept ended %q with %q", got.end, got.body)
	}
	r.fetch(first, "GET", "/first", nil, nil)
	if f := r.until("the close", isClose); f.Reason != "unknown_pin" {
		t.Fatalf("a fetch naming the forgotten pin closed for %q", f.Reason)
	}
	for _, seen := range up.requests() {
		if seen.path == "/first" {
			t.Fatal("the forgotten pin's fetch connected")
		}
	}
}
