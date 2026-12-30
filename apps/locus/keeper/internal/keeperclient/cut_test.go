// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"bytes"
	"context"
	"errors"
	"net"
	"os"
	"strings"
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

// blockedWrite starts a stdin write of 8 MiB to a relay that reads none of
// it, so that it waits on a full socket, and answers its end.
func blockedWrite(t *testing.T, sp *Spawn) <-chan error {
	t.Helper()
	wrote := make(chan error, 1)
	go func() { wrote <- sp.Write(context.Background(), frame.StreamStdin, bytes.Repeat([]byte("s"), 8<<20)) }()
	select {
	case err := <-wrote:
		t.Fatalf("a write to a relay that reads nothing was answered %v", err)
	case <-time.After(300 * time.Millisecond): // sleep-ok: the write fills the socket and waits
	}
	return wrote
}

// failedShort is a stdin write that failed short of WriteBound: the
// relay's connection ended under it.
func failedShort(t *testing.T, wrote <-chan error) error {
	t.Helper()
	select {
	case err := <-wrote:
		if !errors.Is(err, ErrStdinClosed) || errors.Is(err, os.ErrDeadlineExceeded) {
			t.Fatalf("the write failed %v", err)
		}
		return err
	case <-time.After(WriteBound - time.Second):
		t.Fatal("the write was not answered short of its bound")
	}
	return nil
}

// A write that fails because the relay ended is no cut of the client's: a
// relay that closes once its last frame was read and taken, a write in
// flight, leaves Cut false.
func TestAWriteThatFailsOnARelayThatEndedIsNoCut(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	wrote := blockedWrite(t, sp)
	relaySend(t, relay, frame.StreamStdout, "last")
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "last" {
		t.Fatalf("heard %+v", e)
	}
	sp.Taken()
	relay.Close()
	failedShort(t, wrote)
	if sp.Cut() {
		t.Fatal("a relay that ended is cut")
	}
}

// A relay reset under a write in flight, its stdin unread, is no cut of
// the client's either, and what it sent before its end reaches the owner:
// its last frame, written as the owner still owed its word for the one
// before, comes after that word, where closing the connection at the
// failed write lost it.
func TestARelayResetUnderAWriteIsNoCutAndItsLastFrameStillComes(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	wrote := blockedWrite(t, sp)
	relaySend(t, relay, frame.StreamStdout, "first")
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "first" {
		t.Fatalf("heard %+v", e)
	}
	relaySend(t, relay, frame.StreamStdout, "last")
	relay.Close()
	failedShort(t, wrote)
	sp.Taken()
	if e := next(t, sp); e.Kind != EventData || string(e.Data) != "last" {
		t.Fatalf("after the failed write, heard %+v %q", e, e.Data)
	}
	sp.Taken()
	if sp.Cut() {
		t.Fatal("a relay reset under a write is cut")
	}
}

// The channel's loss under a write in flight is no cut of the client's.
func TestTheChannelsLossUnderAWriteIsNoCut(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, _ := attachedProgram(t, c, p)
	wrote := blockedWrite(t, sp)
	p.conn.Close()
	failedShort(t, wrote)
	if e := next(t, sp); e.Kind != EventChannelLost {
		t.Fatalf("heard %v", e.Kind)
	}
	if sp.Cut() {
		t.Fatal("the channel's loss is a cut")
	}
}

// A write the relay does not take within WriteBound is the client's own
// cut: the connection closed under its reader, Cut true.
func TestAWritePastItsBoundIsTheClientsCut(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, _ := attachedProgram(t, c, p)
	err := <-blockedWrite(t, sp)
	if !errors.Is(err, ErrStdinClosed) || !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("the write failed %v", err)
	}
	if !sp.Cut() {
		t.Fatal("a write past its bound left the connection uncut")
	}
}

// A relay that takes a frame slowly, and longer than WriteBound for all of it, but
// goes on taking it, is written to until it has it whole: only one that takes
// nothing for so long is cut.
func TestAFrameTakenSlowlyIsWrittenWhole(t *testing.T) {
	t.Parallel()
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	sp.mu.Lock()
	conn := sp.conn.(*net.UnixConn)
	sp.mu.Unlock()
	if err := conn.SetWriteBuffer(8 << 10); err != nil { // so that the socket itself holds next to none of it
		t.Fatal(err)
	}
	sent := bytes.Repeat([]byte("s"), frame.MaxPayload)
	began, wrote := time.Now(), make(chan error, 1)
	go func() { wrote <- sp.Write(context.Background(), frame.StreamStdin, sent) }()
	want, got := frame.HeaderSize+len(sent), 0
	for piece := make([]byte, 1<<10); got < want; {
		n, err := relay.Read(piece)
		if err != nil {
			t.Fatalf("after %d of %d bytes and %v: %v", got, want, time.Since(began), err)
		}
		got += n
		time.Sleep((WriteBound + 3*time.Second) / 64) // sleep-ok: the relay's own pace, a frame in longer than WriteBound
	}
	if err := <-wrote; err != nil {
		t.Fatalf("the write failed %v", err)
	}
	if took := time.Since(began); took < WriteBound {
		t.Fatalf("the frame was taken in %v, which shows nothing", took)
	}
	if sp.Cut() {
		t.Fatal("a relay that went on reading was cut")
	}
}

// After a write that failed short of its bound on a relay that stays open
// and silent, its reading side shut: the writer writes nothing more, each
// later write answered at once with the same cause; the connection is
// ended by the drain bound from the keeper's released, which follows the
// owner's release, and the release is told once.
func TestAFailedWriteOnARelayThatStaysOpenAndSilentEndsAtTheDrainBoundAfterTheRelease(t *testing.T) {
	c, p, log := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	if err := relay.(*net.UnixConn).CloseRead(); err != nil {
		t.Fatal(err)
	}
	var first error
	for until := time.Now().Add(WriteBound - time.Second); first == nil && time.Now().Before(until); {
		first = sp.Write(context.Background(), frame.StreamStdin, []byte("s"))
	}
	if !errors.Is(first, ErrStdinClosed) || errors.Is(first, os.ErrDeadlineExceeded) {
		t.Fatalf("a write to a relay whose reading side is shut: %v", first)
	}
	began := time.Now()
	later := sp.Write(context.Background(), frame.StreamStdin, []byte("more"))
	if later == nil || later.Error() != first.Error() || time.Since(began) > time.Second {
		t.Fatalf("a later write was answered %v after %v; the first %v", later, time.Since(began), first)
	}
	sp.Release(0)
	if req := p.request(t); req.Type != protocol.TypeRelease {
		t.Fatalf("the client sent %+v", req.Type)
	}
	killed := "SIGKILL"
	p.reply(t, protocol.NewExited(peerSpawnID, nil, &killed, nil))
	p.reply(t, protocol.NewReleased(peerSpawnID))
	released := time.Now()
	var kinds []EventKind
	for {
		e := next(t, sp)
		kinds = append(kinds, e.Kind)
		if e.Kind == EventReleased {
			break
		}
	}
	took := time.Since(released)
	if len(kinds) != 2 || kinds[0] != EventExited || took < DrainBound-200*time.Millisecond || took > DrainBound+2*time.Second {
		t.Fatalf("heard %v, released %v after the keeper's", kinds, took)
	}
	if _, err := sp.Next(context.Background()); !errors.Is(err, ErrSpawnDone) {
		t.Fatalf("after the release: %v", err)
	}
	if _, err := relay.Write([]byte("x")); err == nil {
		t.Fatal("the relay's connection is still open")
	}
	if !strings.Contains(log.String(), "left its connection open past") {
		t.Fatalf("the log: %s", log)
	}
}
