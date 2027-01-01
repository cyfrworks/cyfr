// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

// An interrupt during cyfr up's docker compose up keeps the lock until the
// compose child ends: an update in that window refuses, and the start then
// answers the interrupt and releases the lock.
func TestUpInterruptHoldsTheLockUntilComposeEnds(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.answer("up.block", "")
	result := make(chan error, 1)
	t.Cleanup(func() {
		s.answer("up.release", "")
		select {
		case <-result:
		case <-time.After(5 * time.Second):
		}
	})
	// A context an earlier test's run left cancelled would read as an
	// interrupt before the start: the start's own pull honours it.
	upCmd.SetContext(context.Background())
	go func() { result <- upCmd.RunE(upCmd, nil) }()
	deadline := time.Now().Add(5 * time.Second)
	for !s.hasCall(profiles + "up -d") {
		if time.Now().After(deadline) {
			t.Fatal("cyfr up did not reach docker compose up")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-result:
		t.Fatalf("cyfr up ended before its compose child: %v", err)
	case <-time.After(100 * time.Millisecond):
	}
	if holder := s.engine.held(); holder != "up" {
		t.Fatalf("cyfr up released its lock before compose ended (held by %q)", holder)
	}
	if err := homeStep(context.Background(), io.Discard, io.Discard); err == nil || !strings.Contains(err.Error(), "Another cyfr command is running (`up`)") {
		t.Fatalf("an update was admitted inside the interrupted start: %v", err)
	}
	s.answer("up.release", "")
	select {
	case err := <-result:
		if err == nil || !strings.Contains(err.Error(), "interrupted") {
			t.Fatalf("cyfr up answered %v, want the interrupt", err)
		}
		result <- err
	case <-time.After(5 * time.Second):
		t.Fatal("cyfr up did not end after compose")
	}
	if holder := s.engine.held(); holder != "" {
		t.Fatalf("cyfr up left the lock held, by %s", holder)
	}
}

// An interrupt once CYFR has begun to start, on a CYFR no one is set up on,
// lets the start run to its end, and its last line is what a person needs
// next there: the command that gives the setup link the interrupt kept from
// being said, and with it what the private link goes through.
func TestUpInterruptedOnACYFRNoOneIsSetUpOnNamesTheSetupLink(t *testing.T) {
	s := newUpdateScenario(t, shippedCompose(t), nil)
	s.edit(".env", scenarioEnv+"CYFR_LINK=on\nCYFR_LINK_SECRET="+linkSecret+"\n")
	s.answer("setup-link.out", "http://localhost/setup#"+madeToken+"\n")
	s.fresh()
	sel := headSelection(t, s)
	s.answer("up.block", "")
	result := make(chan error, 1)
	t.Cleanup(func() {
		s.answer("up.release", "")
		select {
		case <-result:
		case <-time.After(5 * time.Second):
		}
	})
	// Cobra keeps the context of the command's last run, another test's.
	upCmd.SetContext(context.Background())
	go func() { result <- upCmd.RunE(upCmd, nil) }()
	for deadline := time.Now().Add(5 * time.Second); !s.hasCall(sel + "up -d"); {
		if time.Now().After(deadline) {
			t.Fatal("cyfr up did not reach docker compose up")
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded wait for the fake compose's up
	}
	delivered := make(chan os.Signal, 1)
	signal.Notify(delivered, os.Interrupt)
	defer signal.Stop(delivered)
	if err := syscall.Kill(os.Getpid(), syscall.SIGINT); err != nil {
		t.Fatal(err)
	}
	select {
	case <-delivered:
	case <-time.After(5 * time.Second):
		t.Fatal("SIGINT was not delivered")
	}
	// Stop waits for the signal dispatch to finish, including delivery to up.
	signal.Stop(delivered)
	s.answer("up.release", "")
	select {
	case err := <-result:
		want := "cyfr up was interrupted after CYFR had begun to start. CYFR runs, and it has no administrator yet. Run `cyfr setup-link` to make its setup link"
		if err == nil || err.Error() != want {
			t.Fatalf("cyfr up answered %v, want %q", err, want)
		}
		result <- err
	case <-time.After(5 * time.Second):
		t.Fatal("cyfr up did not end after compose")
	}
	setupLinkTellsOfTheRelays(t, s)
}

// A signal that arrives after the reads, during the AppArmor profile's
// check, is seen as the stop begins: nothing stops, nothing is
// snapshotted, and the update ends as interrupted before anything stopped.
func TestUpdateOnASignalBeforeTheStopStopsNothing(t *testing.T) {
	for _, sig := range []syscall.Signal{syscall.SIGINT, syscall.SIGTERM} {
		t.Run(sig.String(), func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
			defer stop()
			appArmorOn(t, name)
			loaded := machine.appArmorLoaded
			machine.appArmorLoaded = func(n string) (bool, bool) {
				if err := syscall.Kill(os.Getpid(), sig); err != nil {
					t.Fatal(err)
				}
				select {
				case <-ctx.Done():
				case <-time.After(10 * time.Second):
					t.Fatal("the signal never arrived")
				}
				return loaded(n)
			}
			out, err := s.run(ctx)
			if ctx.Err() == nil {
				t.Fatal("the update never checked the profile")
			}
			if !errors.Is(err, errUpdateInterrupted) {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			s.nothingStopped()
			s.noBackups()
			s.composeUnchanged()
		})
	}
}

// A signal that arrives after the snapshot, while the update lists this
// project's containers or networks, is seen as the switch begins: the old
// stack starts again on the compose file as it was, the snapshot kept
// complete, and the release is not switched.
func TestUpdateOnASignalBeforeTheSwitchSwitchesNothing(t *testing.T) {
	for _, step := range []string{"containers-", "network-ls-"} {
		t.Run(step, func(t *testing.T) {
			s := newUpdateScenario(t, shippedCompose(t), nil)
			ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM)
			defer stop()
			s.signalDuring(ctx, step+projectName(s.project))
			out, err := s.run(ctx)
			if ctx.Err() == nil {
				t.Fatal("the signal never arrived")
			}
			if err == nil || !strings.Contains(err.Error(), "interrupted before the switch") {
				t.Fatalf("update answered %v\n%s", err, out)
			}
			if log := s.log(); !slices.Equal(log[len(log)-2:], started("update")) {
				t.Errorf("the old stack was not started again:\n%s", strings.Join(log, "\n"))
			}
			s.composeUnchanged()
			if got, err := os.ReadFile(filepath.Join(s.snapshotDir(), "snapshot.json")); err != nil || !bytes.Contains(got, []byte(`"complete": true`)) {
				t.Errorf("the backup is not complete: %s (%v)", got, err)
			}
		})
	}
}
