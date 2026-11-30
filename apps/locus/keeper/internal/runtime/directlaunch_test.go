// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"strconv"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/admission"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

// A start in flight when the launcher closes, its runner started but not yet
// registered, is refused, and its runner is reaped before the start answers:
// once Close has returned and every start has answered, nothing the launcher
// started lives.
func TestAStartInFlightWhenTheLauncherClosesLeavesNoRunner(t *testing.T) {
	d := NewDirectLauncher(runnerPath)
	t.Cleanup(d.Close)
	started := make(chan *directSpawn, 1)
	goOn := make(chan struct{})
	d.start = func(id string, argv []string, env map[string]string, forget func(*directSpawn)) (*directSpawn, error) {
		s, err := startDirect(id, argv, env, forget)
		if err == nil {
			started <- s
			<-goOn
		}
		return s, err
	}
	type answer struct {
		spawn Spawn
		err   error
	}
	answered := make(chan answer, 1)
	go func() {
		sp, err := d.Spawn(protocol.Request{Argv: []string{"/bin/sh", "-c", "exec sleep 60"}})
		answered <- answer{sp, err}
	}()
	var s *directSpawn
	select {
	case s = <-started:
	case <-time.After(bounded):
		t.Fatalf("the runner did not start within %v", bounded)
	}
	// Ended by its handle, which the runtime refuses once it is reaped, if
	// the launcher left it running.
	t.Cleanup(func() { _ = s.proc.Kill() })
	d.Close()
	close(goOn)
	var a answer
	select {
	case a = <-answered:
	case <-time.After(bounded):
		t.Fatalf("the start did not answer within %v", bounded)
	}
	if a.err == nil {
		t.Errorf("a start the launcher's Close met in flight was answered %v", a.spawn)
	}
	select {
	case <-s.reaped:
	default:
		t.Fatalf("runner %s outlived the launcher's Close and its start's answer", s.id)
	}
}

// A runner that moves itself out of its own process group, where a signal to
// that group misses it, and never ends by itself, is still ended by Close's
// kill, which returns with it reaped.
func TestARunnerThatLeavesItsGroupIsEndedByClose(t *testing.T) {
	d := NewDirectLauncher(runnerPath)
	t.Cleanup(d.Close)
	// It joins this test's own group, which is in its session, says so, and
	// waits until it is ended.
	script := "import os, signal, sys\nos.setpgid(0, int(sys.argv[1]))\nos.write(3, b'moved\\n')\nwhile True:\n    signal.pause()\n"
	sp, err := d.Spawn(protocol.Request{Argv: []string{"python3", "-c", script, strconv.Itoa(syscall.Getpgrp())}})
	if err != nil {
		t.Fatal(err)
	}
	s := sp.(*directSpawn)
	// Ended by its handle, which the runtime refuses once it is reaped, if
	// the launcher left it running.
	t.Cleanup(func() { _ = s.proc.Kill() })
	ctx, cancel := context.WithTimeout(context.Background(), bounded)
	defer cancel()
	for moved := false; !moved; {
		e, err := s.Next(ctx)
		if err != nil {
			t.Fatalf("the runner did not say it moved: %v", err)
		}
		if e.Kind == keeperclient.EventData {
			moved = e.Stream == frame.StreamControl && string(e.Data) == "moved\n"
			s.Taken()
		}
	}
	if pgid, err := syscall.Getpgid(s.pid); err != nil || pgid != syscall.Getpgrp() {
		t.Fatalf("the runner's group is %d (%v); this test's is %d", pgid, err, syscall.Getpgrp())
	}
	closed := make(chan struct{})
	go func() { d.Close(); close(closed) }()
	select {
	case <-closed:
	case <-time.After(bounded):
		t.Fatalf("Close did not return within %v with a runner out of its group", bounded)
	}
	select {
	case <-s.reaped:
	default:
		t.Fatal("Close returned with the runner out of its group unreaped")
	}
	for {
		e, err := s.Next(ctx)
		if err != nil {
			t.Fatalf("the runner's exit was not told: %v", err)
		}
		if e.Kind == keeperclient.EventData {
			s.Taken()
		}
		if e.Kind == keeperclient.EventExited {
			if e.Exit.Code != nil || e.Exit.Signal == nil || *e.Exit.Signal != "SIGKILL" {
				t.Fatalf("the runner ended %+v, not by the kill", e.Exit)
			}
			return
		}
	}
}

// The launcher answers its pool's size as a keeper given no count of
// runners does, the default and not the image's whole range: a suite on it
// keeps no more runners than a person who sets nothing.
func TestTheDirectLaunchersPoolIsTheDefaultCountOfRunners(t *testing.T) {
	d := NewDirectLauncher(runnerPath)
	t.Cleanup(d.Close)
	reply, err := d.Ask(context.Background(), protocol.Request{Type: protocol.TypePool, ID: "p", Pool: RunnerPool})
	want := protocol.NewPoolReply("p", RunnerPool, admission.DefaultRunners, admission.DefaultRunners, 0)
	if err != nil || reply != want || admission.DefaultRunners != 8 {
		t.Fatalf("the pool answered %+v, %v; want %+v, and the default 8", reply, err, want)
	}
}
