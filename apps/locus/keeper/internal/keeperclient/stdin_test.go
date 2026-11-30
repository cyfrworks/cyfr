// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"bytes"
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
)

// A spawn's standard input: what a build's run writes, its end, and why a
// write of it failed.

// EndStdin is a zero-length stdin frame written after every write queued
// before it, the first of them held for the relay's attach among them, and
// no stdin write is taken after it.
func TestEndStdinEndsStdinAfterTheWritesBeforeIt(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	ctx := context.Background()
	if err := sp.Write(ctx, frame.StreamStdin, []byte("an archive")); err != nil {
		t.Fatal(err)
	}
	if err := sp.EndStdin(ctx); err != nil {
		t.Fatal(err)
	}
	if err := sp.Write(ctx, frame.StreamStdin, []byte("more")); !errors.Is(err, ErrStdinClosed) {
		t.Fatalf("a stdin write after its end: %v", err)
	}
	if err := sp.EndStdin(ctx); !errors.Is(err, ErrStdinClosed) {
		t.Fatalf("a second end: %v", err)
	}
	_ = relay.SetReadDeadline(time.Now().Add(5 * time.Second))
	scratch := make([]byte, frame.MaxPayload)
	for i, want := range []string{"an archive", ""} {
		stream, payload, err := frame.Read(relay, scratch)
		if err != nil || stream != frame.StreamStdin || string(payload) != want {
			t.Fatalf("frame %d: stream %d, %q, %v; want stdin %q", i, stream, payload, err, want)
		}
	}
}

// A stdin write past WriteBound, to a relay that takes nothing, keeps its
// cause under ErrStdinClosed: the run tells it from a relay that ended.
func TestAStdinWritePastTheWriteBoundKeepsItsCause(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, _ := attachedProgram(t, c, p)
	start := time.Now()
	err := sp.Write(context.Background(), frame.StreamStdin, bytes.Repeat([]byte("s"), 8<<20))
	if !errors.Is(err, ErrStdinClosed) || !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("a write the relay never takes: %v", err)
	}
	if took := time.Since(start); took < WriteBound {
		t.Fatalf("refused after %v, before the write bound", took)
	}
}

// A stdin write to a relay that ended, its spawn gone, is ErrStdinClosed
// and no write bound's.
func TestAStdinWriteToARelayThatEndedIsNoWriteBounds(t *testing.T) {
	c, p, _ := newPeer(t)
	sp, relay := attachedProgram(t, c, p)
	relay.Close()
	var err error
	deadline := time.Now().Add(10 * time.Second)
	for err == nil && time.Now().Before(deadline) {
		err = sp.Write(context.Background(), frame.StreamStdin, bytes.Repeat([]byte("s"), 1<<20))
	}
	if !errors.Is(err, ErrStdinClosed) || errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("a write to a relay that ended: %v", err)
	}
}
