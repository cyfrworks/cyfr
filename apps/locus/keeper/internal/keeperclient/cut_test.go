// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// Cut tells a connection this client closed under its reader, its owner
// having taken nothing for DrainBound once its spawn's end began, from one
// that ended on its own.
func TestCutIsTrueOnlyOnceTheClientClosedTheConnectionUnderItsReader(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	relaySend(t, relay, frame.StreamStdout, "taken")
	if e := next(t, sp); e.Kind != EventData {
		t.Fatalf("heard %v", e.Kind)
	}
	sp.Taken()
	if sp.Cut() {
		t.Fatal("cut before anything was")
	}
	relaySend(t, relay, frame.StreamStdout, "owed")
	if e := next(t, sp); e.Kind != EventData {
		t.Fatalf("heard %v", e.Kind)
	}
	code := 0
	p.reply(t, protocol.NewExited(peerSpawnID, &code, nil, nil))
	deadline := time.Now().Add(DrainBound + 5*time.Second)
	for !sp.Cut() && time.Now().Before(deadline) {
		time.Sleep(50 * time.Millisecond) // sleep-ok: polls the drain bound's cut, bounded by its deadline
	}
	if !sp.Cut() {
		t.Fatal("an owner that took nothing for the drain bound after the exit left its connection uncut")
	}

	c2, p2, _ := newPeer(t)
	sp2, relay2 := attachedProgram(t, c2, p2)
	relay2.Close()
	p2.reply(t, protocol.NewExited(peerSpawnID, &code, nil, nil))
	p2.reply(t, protocol.NewReleased(peerSpawnID))
	for {
		e := next(t, sp2)
		if e.Kind == EventReleased {
			break
		}
	}
	if sp2.Cut() {
		t.Fatal("a connection that ended on its own is cut")
	}
}
