// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"bytes"
	"context"
	"errors"
	"net"
	"os"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// A spawn's standard input: what a build's run writes, its end, and why a
// write of it failed.

// EndStdin is a zero-length stdin frame written after the write queued
// before it, on a relay that attached first, and no stdin write, nor a
// second end, is taken after it.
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

type timedOutStdinConn struct {
	net.Conn
	complete bool
}

func (c timedOutStdinConn) Write(data []byte) (int, error) {
	if c.complete {
		return len(data), os.ErrDeadlineExceeded
	}
	return 0, os.ErrDeadlineExceeded
}

func TestStdinTimeoutFaultKeepsTheRelayOpenUntilTheLeaderEnds(t *testing.T) {
	for _, tc := range []struct {
		name                             string
		exitBeforeCut, complete, retired bool
	}{
		{name: "keeper report first", exitBeforeCut: true},
		{name: "relay cut first", complete: true, retired: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			host, peer := net.Pipe()
			t.Cleanup(func() { _ = host.Close(); _ = peer.Close() })
			s := newSpawn(nil, "", "", false)
			if !s.attached(timedOutStdinConn{Conn: host, complete: tc.complete}) || next(t, s).Kind != EventAttached {
				t.Fatal("the relay did not attach")
			}
			code := 1
			report := protocol.NewExited(peerSpawnID, &code, nil, nil)
			report.Retired = tc.retired
			if tc.exitBeforeCut {
				s.exited(report)
			}

			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()
			if err := s.Write(ctx, frame.StreamStdin, []byte("input")); !errors.Is(err, os.ErrDeadlineExceeded) ||
				errors.Is(err, ErrStdinMayHaveBeenDelivered) != tc.complete {
				t.Fatalf("the write answered %v", err)
			}
			if !tc.exitBeforeCut {
				s.exited(report)
			}
			if e := next(t, s); e.Kind != EventRelayFault || e.Code != RelayStdinTimeout {
				t.Fatalf("the first event after the timeout was %v", e)
			}
			_ = peer.SetWriteDeadline(time.Now().Add(time.Second))
			if err := frame.Write(peer, frame.StreamStdout, []byte("last")); err != nil {
				t.Fatalf("the relay could not write its last output: %v", err)
			}
			if e := next(t, s); e.Kind != EventData || string(e.Data) != "last" {
				t.Fatalf("the relay did not hand over its last output: %v", e)
			}
			s.Taken()
			_ = peer.Close()
			if e := next(t, s); e.Kind != EventExited || e.Exit.Code == nil || *e.Exit.Code != code || e.Exit.Retired != tc.retired {
				t.Fatalf("the event after the relay fault was %v, retired %t", e, e.Exit.Retired)
			}
			if err := s.Write(ctx, frame.StreamStdin, []byte("more")); !errors.Is(err, os.ErrDeadlineExceeded) || errors.Is(err, ErrStdinMayHaveBeenDelivered) {
				t.Fatalf("a later write answered %v", err)
			}
		})
	}
}
