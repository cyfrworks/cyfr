// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"context"
	"errors"
	"net"
	"os"
	"reflect"
	"slices"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// A relay that ends before this client's handshake of its connection: the
// keeper reports the spawn exited and released with no relay attached.

// releasedUnattached is a spawn without a control channel the peer made,
// reported exited and released before its relay attached, and the
// request's attach: its owner has heard it made, and its exit is held for
// what a relay may still carry.
func releasedUnattached(t *testing.T) (*Spawn, protocol.Request, *peer) {
	t.Helper()
	c, p, _ := newPeer(t)
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "build", Argv: []string{"/bin/sh"}})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	p.reply(t, protocol.NewSpawned(req.ID, peerSpawnID, 20001, 41))
	code := 0
	p.reply(t, protocol.NewExited(peerSpawnID, &code, nil, nil))
	p.reply(t, protocol.NewReleased(peerSpawnID))
	if e := next(t, sp); e.Kind != EventSpawned {
		t.Fatalf("heard %v", e.Kind)
	}
	return sp, req, p
}

// lateRelay attaches as req's relay and writes frames, then ends.
func lateRelay(t *testing.T, req protocol.Request, frames ...[2]string) net.Conn {
	t.Helper()
	relay, err := net.Dial("unix", req.Attach.Path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { relay.Close() })
	if err := frame.Write(relay, frame.StreamAttach, []byte(req.Attach.Token)); err != nil {
		t.Fatal(err)
	}
	for _, f := range frames {
		relaySend(t, relay, f[0][0], f[1])
	}
	return relay
}

// A relay that attaches after the keeper's released, within DrainBound, is
// read to its end, and only then are the exit and the release told, once.
func TestARelayAttachingAfterTheReleaseIsReadWholeThenReleased(t *testing.T) {
	sp, req, _ := releasedUnattached(t)
	if e, quiet := quiet(sp, 300*time.Millisecond); !quiet {
		t.Fatalf("heard %v before the relay attached or the bound passed", e.Kind)
	}
	relay := lateRelay(t, req, [2]string{string(frame.StreamStdout), "out"}, [2]string{string(frame.StreamStderr), "err"})
	relay.Close()
	got := map[byte]string{}
	var kinds []EventKind
	for {
		e, err := sp.Next(context.Background())
		if errors.Is(err, ErrSpawnDone) {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		kinds = append(kinds, e.Kind)
		if e.Kind == EventData {
			got[e.Stream] += string(e.Data)
			sp.Taken()
		}
	}
	if got[frame.StreamStdout] != "out" || got[frame.StreamStderr] != "err" || kinds[0] != EventAttached ||
		!slices.Equal(kinds[len(kinds)-2:], []EventKind{EventExited, EventReleased}) || count(kinds, EventReleased) != 1 || count(kinds, EventExited) != 1 {
		t.Fatalf("heard %v, %q", kinds, got)
	}
}

func count(kinds []EventKind, k EventKind) int {
	n := 0
	for _, x := range kinds {
		if x == k {
			n++
		}
	}
	return n
}

// A relay that never attaches leaves the exit and the release told at
// DrainBound, the spawn's writes refused from the keeper's released, and
// nothing after them.
func TestARelayThatNeverAttachesIsReleasedAtTheBound(t *testing.T) {
	start := time.Now()
	sp, _, _ := releasedUnattached(t)
	if err := sp.Write(context.Background(), frame.StreamStdin, []byte("x")); !errors.Is(err, ErrStdinClosed) {
		t.Fatalf("a write after the keeper's released: %v", err)
	}
	for _, want := range []EventKind{EventExited, EventReleased} {
		if e := next(t, sp); e.Kind != want || time.Since(start) < DrainBound {
			t.Fatalf("heard %v after %v, want %v at the bound", e.Kind, time.Since(start), want)
		}
	}
	if _, err := sp.Next(context.Background()); !errors.Is(err, ErrSpawnDone) {
		t.Fatalf("after the release: %v", err)
	}
}

// A relay that attaches past the bound is refused, its connection closed,
// as an attach after the release always was.
func TestARelayAttachingPastTheBoundIsRefused(t *testing.T) {
	sp, req, _ := releasedUnattached(t)
	for _, want := range []EventKind{EventExited, EventReleased} {
		if e := next(t, sp); e.Kind != want {
			t.Fatalf("heard %v, want %v", e.Kind, want)
		}
	}
	relay := lateRelay(t, req)
	_ = relay.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := relay.Read(make([]byte, 1)); err == nil || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("a relay attaching past the bound was not closed: %v", err)
	}
}

// The channel lost while a spawn waits past the keeper's released for its
// relay is the spawn's last event, and ends that wait: its timer outlives
// nothing of the spawn.
func TestTheChannelsLossEndsTheWaitForALateAttach(t *testing.T) {
	sp, _, p := releasedUnattached(t)
	waiting := func() bool {
		sp.mu.Lock()
		defer sp.mu.Unlock()
		return sp.lateAttach != nil
	}
	for until := time.Now().Add(2 * time.Second); !waiting(); {
		if time.Now().After(until) {
			t.Fatal("the wait for a late attach never began")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded check that the keeper's released was read
	}
	p.conn.Close()
	if e := next(t, sp); e.Kind != EventChannelLost {
		t.Fatalf("heard %v", e.Kind)
	}
	if _, err := sp.Next(context.Background()); !errors.Is(err, ErrSpawnDone) {
		t.Fatalf("after the channel's loss: %v", err)
	}
	if waiting() {
		t.Fatal("the wait for a late attach outlived the channel")
	}
}

// An exit the keeper reports before the spawn's relay attached is told
// only after what the relay carried: a relay that attaches then, before
// the release, writes and ends, and its owner hears the attach, the data,
// then the exit.
func TestAnExitReportedBeforeTheRelayAttachedIsToldAfterWhatItCarried(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "build", Argv: []string{"/bin/sh"}})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	p.reply(t, protocol.NewSpawned(req.ID, peerSpawnID, 20001, 41))
	code := 0
	p.reply(t, protocol.NewExited(peerSpawnID, &code, nil, nil))
	if e := next(t, sp); e.Kind != EventSpawned {
		t.Fatalf("heard %v", e.Kind)
	}
	if e, silent := quiet(sp, 300*time.Millisecond); !silent {
		t.Fatalf("before the relay attached, heard %v", e.Kind)
	}
	relay := lateRelay(t, req, [2]string{string(frame.StreamStdout), "out"})
	relay.Close()
	var kinds []EventKind
	for e := next(t, sp); e.Kind != EventExited; e = next(t, sp) {
		kinds = append(kinds, e.Kind)
		if e.Kind == EventData {
			sp.Taken()
		}
	}
	if !slices.Equal(kinds, []EventKind{EventAttached, EventData}) {
		t.Fatalf("before the exit, heard %v", kinds)
	}
	p.reply(t, protocol.NewReleased(peerSpawnID))
	if e := next(t, sp); e.Kind != EventReleased {
		t.Fatalf("after the exit, heard %v", e.Kind)
	}
}

// A spawn the keeper refused once made ran nothing: its released is told
// at once, with no wait for a relay.
func TestASpawnRefusedOnceMadeIsReleasedAtOnce(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "build", Argv: []string{"/bin/sh"}})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	p.reply(t, protocol.NewError(req.ID, peerSpawnID, "exec_failed"))
	p.reply(t, protocol.NewReleased(peerSpawnID))
	start := time.Now()
	for _, want := range []EventKind{EventRefused, EventReleased} {
		if e := next(t, sp); e.Kind != want {
			t.Fatalf("heard %v, want %v", e.Kind, want)
		}
	}
	if took := time.Since(start); took >= DrainBound {
		t.Fatalf("released after %v", took)
	}
}

// A spawn in a person's VM the VM had no room for is refused for room once
// made: its refusal carries what holds the VM to the spawn's owner.
func TestASpawnRefusedForRoomOnceMadeCarriesItsHeld(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, err := c.Spawn(protocol.Request{Place: "pl-1", Pool: "backends", Argv: []string{"/bin/sh"}})
	if err != nil {
		t.Fatal(err)
	}
	req := p.request(t)
	held := protocol.Held{Need: 384 << 20, Free: 128 << 20, Mine: []protocol.Holding{{Kind: protocol.KindProgram, Subject: "mcp_one", Bytes: 7 << 30}}}
	refusal := protocol.NewNoMemory(req.ID, held)
	refusal.SpawnID = peerSpawnID
	p.reply(t, refusal)
	if e := next(t, sp); e.Kind != EventRefused || e.Code != protocol.CodeNoMemory || e.SpawnID != peerSpawnID ||
		e.Held == nil || !reflect.DeepEqual(*e.Held, held) {
		t.Fatalf("heard %+v", e)
	}
}
