// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"testing"
	"time"
)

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
