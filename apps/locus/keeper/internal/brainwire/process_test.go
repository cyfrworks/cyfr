// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package brainwire

import (
	"io"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"

	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// A harness that goes on after its input closes, as Claude Code 2.1.323
// does while a request to its model streams (17.6 s measured), is
// asked to end with a TERM before it is killed at the bound, and its own
// end is the one Stop waits for.
func TestAHarnessThatGoesOnAfterItsInputIsAskedToEndBeforeItIsKilled(t *testing.T) {
	p, err := spawn([]string{"/bin/sh", "-c", "trap 'exit 7' TERM; while :; do sleep 0.05; done"}, nil, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	started := time.Now()
	p.Stop()
	<-p.Done
	if p.Status != 7 {
		t.Fatalf("the harness ended by its own exit on TERM, not killed: status %d", p.Status)
	}
	if took := time.Since(started); took < 2*time.Second || took >= 5*time.Second {
		t.Fatalf("the ordinary stop signalled outside its window: %v", took)
	}
}

// A harness that ends when its input closes is not signalled at all.
func TestAHarnessThatEndsWithItsInputIsNotSignalled(t *testing.T) {
	p, err := spawn([]string{"/bin/sh", "-c", "trap 'exit 7' TERM; cat >/dev/null; exit 3"}, nil, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	p.Stop()
	<-p.Done
	if p.Status != 3 {
		t.Fatalf("the harness ended by itself: status %d", p.Status)
	}
}

func TestAStubbornHarnessIsReapedWithinTheKeepersGrace(t *testing.T) {
	c := NewConn("standin", io.Discard, io.Discard)
	marker := filepath.Join(t.TempDir(), "input-ended")
	p, err := c.Spawn([]string{"/bin/sh", "-c", "trap '' TERM; cat >/dev/null; touch \"$1\"; while :; do sleep 0.05; done", "standin", marker})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(p.Stop)
	done := make(chan struct{})
	go func() { p.Stop(); close(done) }()
	for due := time.Now().Add(time.Second); ; {
		if _, err := os.Stat(marker); err == nil {
			break
		}
		if time.Now().After(due) {
			t.Fatal("the harness did not see EOF")
		}
		time.Sleep(5 * time.Millisecond) // sleep-ok: bounded poll for the stand-in's marker
	}

	began := time.Now()
	c.BeginClose()
	<-done
	if took, grace := time.Since(began), time.Duration(lb.StopGraceMs)*time.Millisecond; took >= grace {
		t.Fatalf("the harness took %v to reap with %v of keeper grace", took, grace)
	}
	select {
	case <-p.Done:
	default:
		t.Fatal("the harness outlived the close")
	}
}

func TestAHarnessCanUseTheCloseTimeLeftAfterEOF(t *testing.T) {
	c := NewConn("standin", io.Discard, io.Discard)
	p, err := c.Spawn([]string{"/bin/sh", "-c", "cat >/dev/null; sleep 1.4; exit 7"})
	if err != nil {
		t.Fatal(err)
	}
	c.BeginClose()
	p.Stop()
	if p.Status != 7 {
		t.Fatalf("the harness was cut off before its own exit: status %d", p.Status)
	}
}

// A variable the driver sets for its program stands there once, as the driver
// set it, though the row names it too: some programs read the first of two and
// some the last. The row's others are as they were.
func TestAProgramsEnvironmentIsTheDriversOverTheRowsOwn(t *testing.T) {
	t.Setenv("STANDIN_ASKS", "1")
	t.Setenv("STANDIN_ASKS_TOO", "the row's")
	c := NewConn("standin", io.Discard, io.Discard)
	c.Env = []string{"STANDIN_ASKS=0"}
	p, err := c.Spawn([]string{"/bin/sh", "-c", `tr '\0' '\n' < /proc/$$/environ | grep '^STANDIN_ASKS'`})
	if err != nil {
		t.Fatal(err)
	}
	var named []string
	for ended := false; !ended; {
		select {
		case line := <-p.Lines:
			named = append(named, string(line))
		case <-p.Done:
			ended = true
		}
	}
	if !slices.Equal(named, []string{"STANDIN_ASKS_TOO=the row's", "STANDIN_ASKS=0"}) {
		t.Fatalf("one value of the driver's, and the row's other variables as they were: %q", named)
	}
}
