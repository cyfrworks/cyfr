// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

func waitForCloseFixture(t *testing.T, ready func() bool) {
	t.Helper()
	for until := time.Now().Add(5 * time.Second); !ready(); {
		if time.Now().After(until) {
			t.Fatal("the stand-in did not reach the operation to close")
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: bounded poll for the stand-in
	}
}

func endsWithinGrace(t *testing.T, s *wireSession) {
	t.Helper()
	began := time.Now()
	if status := s.end(); status != 0 {
		t.Fatalf("the driver ended with status %d", status)
	}
	if took := time.Since(began); took >= time.Duration(lb.StopGraceMs)*time.Millisecond {
		t.Fatalf("the driver took %v to close", took)
	}
}

func TestACloseWhileAListingsSessionIsMadeStillRemovesIt(t *testing.T) {
	t.Setenv("FAKE_NEW_TAKES", "350ms")
	s := startOpenCode(t, "")
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	waitForCloseFixture(t, func() bool { return len(fakeSessions(s.home)) == 1 })
	endsWithinGrace(t, s)
	if left := fakeSessions(s.home); len(left) != 0 {
		t.Fatalf("the listing left its session: %v", left)
	}
}

func TestAStopBetweenListingRequestsLeavesTheHarnessForRemoval(t *testing.T) {
	s := startOpenCode(t, "")
	s.expect("hello")
	stop := make(chan struct{})
	o, err := s.d.open(stop)
	if err != nil {
		t.Fatal(err)
	}
	defer o.close()
	cwd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	made, why := s.d.fresh(o, cwd, "list its models")
	if why != (left{}) {
		t.Fatalf("the listing could not make its session: %+v", why)
	}
	close(stop)
	if _, err := o.selectEach(made.SessionID, time.Now().Add(time.Minute)); !errors.Is(err, brainwire.ErrUnanswered) {
		t.Fatalf("a listing after its stop answered %v", err)
	}
	if !s.d.discard(o, made.SessionID) {
		t.Fatal("the listing's harness could no longer remove its session")
	}
	s.end()
}

func TestACloseWhileGrokRemovesAListingsSession(t *testing.T) {
	for _, tc := range []struct {
		name, duration string
		left           int
	}{
		{"within the deadline", "800ms", 0},
		{"past the deadline", "6s", 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("FAKE_CLEAN_TAKES", tc.duration)
			s := startGrok(t, "")
			s.expect("hello")
			s.send(map[string]any{"t": "models", "id": "mdl_1"})
			waitForCloseFixture(t, func() bool {
				_, err := os.Stat(filepath.Join(s.home, "fake-removal-started"))
				return err == nil
			})
			endsWithinGrace(t, s)
			if left := fakeSessions(s.home); len(left) != tc.left {
				t.Fatalf("Grok kept %v after close, want %d sessions", left, tc.left)
			}
		})
	}
}

// Nobody waits for what a listing leaves to be tidied up: it is answered once
// the program named its models, and a second one and a start go on beside that.
func TestAListingIsAnsweredBeforeItsSessionIsRemoved(t *testing.T) {
	t.Setenv("FAKE_CLEAN_TAKES", "900ms")
	s := startGrok(t, "")
	s.expect("hello")
	for _, id := range []string{"mdl_1", "mdl_2"} {
		began := time.Now()
		s.send(map[string]any{"t": "models", "id": id})
		if e := s.expect("models"); len(e["models"].([]any)) != 2 {
			t.Fatalf("the listing names both models: %v", e)
		}
		if took := time.Since(began); took >= 900*time.Millisecond {
			t.Fatalf("the listing waited %v for its session to be removed", took)
		}
	}
	waitForCloseFixture(t, func() bool { return len(fakeSessions(s.home)) == 0 })
	endsWithinGrace(t, s)
}

// A program that opens no session in time is no reason to have a person wait:
// the listing says so, and the session is removed all the same once it is there.
func TestAListingEndsInTimeAndItsLateSessionIsRemoved(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	t.Setenv(fakeEnv, "1")
	t.Setenv("FAKE_OPENCODE", "1")
	t.Setenv("FAKE_NEW_TAKES", "600ms")
	s := startDriverWith(t, opencode, os.Getenv("HOME"), func(d *driver) { d.modelsWait = 300 * time.Millisecond })
	s.expect("hello")
	s.send(map[string]any{"t": "models", "id": "mdl_1"})
	waitForCloseFixture(t, func() bool { return len(fakeSessions(s.home)) == 1 })
	if e := s.expect("refused"); e["reason"] != "OpenCode did not list its models in time." || e["why"] != nil {
		t.Fatalf("a listing past its time says so: %v", e)
	}
	waitForCloseFixture(t, func() bool { return len(fakeSessions(s.home)) == 0 })
	endsWithinGrace(t, s)
}

func TestACloseWithAStatusAndATurnUsesOneDeadline(t *testing.T) {
	t.Setenv("FAKE_HOLD", "1")
	t.Setenv("FAKE_DEAF_CANCEL", "1")
	t.Setenv("FAKE_AUTH_STATUS", "hold")
	s := startDriver(t)
	startFresh(s, map[string]any{})
	postText(s, "stp_slow", "trn_1", "slow")
	s.expect("text")
	s.send(map[string]any{"t": "status", "id": "sts_1"})
	waitForCloseFixture(t, func() bool {
		log, _ := os.ReadFile(filepath.Join(s.home, "fake-acp.log"))
		return strings.Contains(string(log), "\nstatus\n")
	})
	endsWithinGrace(t, s)
}
