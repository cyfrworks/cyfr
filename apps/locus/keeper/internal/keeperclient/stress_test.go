// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"context"
	"errors"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// Opus3's stress cases (review of pull request 695): the channel's loss
// racing every kind of caller, and writes racing a relay's close and the
// keeper's release, each answered and none left in the table.

// Stress: the channel's loss racing many callers, owners and writes: every
// one answered, under the race detector.
func TestTheChannelsLossAnswersEveryCallerItRaces(t *testing.T) {
	for round := range 30 {
		c, p, _ := newPeer(t)
		sp, relay := attachedSpawn(t, c, p)
		go func() {
			for {
				if _, err := p.lines.ReadBytes('\n'); err != nil {
					return
				}
			}
		}()
		done := make(chan error, 64)
		for i := range 16 {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
				defer cancel()
				switch i % 4 {
				case 0:
					_, err := c.Ask(ctx, protocol.Request{Type: protocol.TypePool, Pool: "runner"})
					done <- err
				case 1:
					_, err := c.Place(ctx, protocol.Request{ID: "pl-" + string(rune('a'+i)), Kind: protocol.KindRun})
					done <- err
				case 2:
					done <- sp.Write(ctx, frame.StreamControl, []byte("x"))
				case 3:
					s2, err := c.Spawn(protocol.Request{Place: "pl-z" + string(rune('a'+i)), Pool: "runner", Argv: []string{"/bin/r"}, Control: true})
					if err != nil {
						done <- err
						return
					}
					for {
						e, err := s2.Next(ctx)
						if err != nil {
							done <- err
							return
						}
						if e.Kind == EventChannelLost {
							done <- nil
							return
						}
					}
				}
			}()
		}
		if round%2 == 0 {
			_ = relay.Close()
		}
		time.Sleep(time.Duration(round%5) * time.Millisecond) // sleep-ok: varies the race from round to round
		_ = p.conn.Close()
		for range 16 {
			select {
			case err := <-done:
				if errors.Is(err, context.DeadlineExceeded) {
					t.Fatalf("round %d: a caller was never answered", round)
				}
			case <-time.After(25 * time.Second):
				t.Fatalf("round %d: a caller hung", round)
			}
		}
		for {
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			e, err := sp.Next(ctx)
			cancel()
			if errors.Is(err, ErrSpawnDone) {
				break
			}
			if err != nil {
				t.Fatalf("round %d: the owner hung: %v", round, err)
			}
			if e.Kind == EventData {
				sp.Taken()
			}
		}
		c.mu.Lock()
		n := len(c.asks) + len(c.spawns) + len(c.tokens) + len(c.places) + len(c.named)
		c.mu.Unlock()
		if n != 0 {
			t.Fatalf("round %d: the table holds %d entries after the loss", round, n)
		}
	}
}

// Stress: writes racing the relay's close and the keeper's release; every
// write answered, the owner's last event Released.
func TestWritesRacingTheRelaysCloseAndTheReleaseAreEachAnswered(t *testing.T) {
	for round := range 30 {
		c, p, _ := newPeer(t)
		sp, relay := attachedSpawn(t, c, p)
		go func() { _, _ = io.Copy(io.Discard, relay) }()
		done := make(chan error, 8)
		for range 6 {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
				defer cancel()
				done <- sp.Write(ctx, frame.StreamControl, []byte(strings.Repeat("y", 70000)))
			}()
		}
		sp.Release(0)
		_ = p.request(t)
		time.Sleep(time.Duration(round%4) * time.Millisecond) // sleep-ok: varies the race from round to round
		_ = relay.Close()
		p.reply(t, protocol.NewReleased(strings.Repeat("cd", 16)))
		for range 6 {
			select {
			case err := <-done:
				if errors.Is(err, context.DeadlineExceeded) {
					t.Fatalf("round %d: a write was never answered", round)
				}
			case <-time.After(25 * time.Second):
				t.Fatalf("round %d: a write hung", round)
			}
		}
		var last EventKind
		for {
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			e, err := sp.Next(ctx)
			cancel()
			if errors.Is(err, ErrSpawnDone) {
				break
			}
			if err != nil {
				t.Fatalf("round %d: the owner hung: %v", round, err)
			}
			last = e.Kind
			if e.Kind == EventData {
				sp.Taken()
			}
		}
		if last != EventReleased {
			t.Fatalf("round %d: the last event is %v", round, last)
		}
	}
}
