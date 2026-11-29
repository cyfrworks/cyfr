// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"fmt"
	"net"
	"net/http"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
)

// A start's deadline is its assignment's claim_by, on the monotonic clock,
// never further off than the claim window and never past: one past is now.
func TestAStartsDeadlineIsItsClaimByWithinTheClaimWindow(t *testing.T) {
	now := time.Now()
	ms := uint64(now.UnixMilli())
	for why, c := range map[string]struct {
		claimBy uint64
		want    time.Duration
	}{
		"within the window":  {ms + 10_000, 10 * time.Second},
		"past the window":    {ms + 60_000, claimWindow},
		"already past":       {ms - 1_000, 0},
		"none":               {0, 0},
		"as far as a uint64": {1<<64 - 1, claimWindow},
	} {
		if got := deadline(assignment.Assignment{ClaimBy: c.claimBy}, now).Sub(now); got != c.want {
			t.Errorf("%s: %v; want %v", why, got, c.want)
		}
	}
}

// A pool request declaring a body past the bound is refused 413 before a
// byte of it is sent, its connection closed.
func TestAPoolBodyDeclaredPastItsBoundIsRefusedBeforeAByteIsSent(t *testing.T) {
	key := runtimetest.NewServiceKey(t, testService)
	addr, _ := bareListener(t, key.Hex, &reportKeeper{})
	body := make([]byte, locuspool.MaxRequestBytes+1)
	worker, _ := macenvelope.DecodeRoot(key.Hex)
	signed := poolHeader(t, macenvelope.Label("runtime")+"/pool", locuspool.HeldPoolKey(worker), time.Now().UnixMilli(), body)
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: worker\r\nContent-Length: %d\r\nX-Cyfr-Auth: %s\r\n\r\n", locuspool.Route, len(body), signed); err != nil {
		t.Fatal(err)
	}
	_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil || resp.StatusCode != 413 || !resp.Close {
		t.Fatalf("answered %+v, %v", resp, err)
	}
}
