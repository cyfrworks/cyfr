// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"context"
	"os"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/directchild"
	"github.com/cyfr/locus/keeper/internal/directchild/directchildtest"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
)

// A start in flight when the launcher closes, its runner started but not yet
// registered, is refused, and its runner is reaped before the start answers:
// once Close has returned and every start has answered, nothing the launcher
// started lives.
func TestAStartInFlightWhenTheLauncherClosesLeavesNoRunner(t *testing.T) {
	d := NewDirectLauncher(runnerPath, locushomes.Folder(t.TempDir()))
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
	// Ended, if the launcher left it running, by a kill that signals
	// nothing once it is reaped.
	t.Cleanup(s.child.Kill)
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
	case <-s.child.Done():
	default:
		t.Fatalf("runner %s outlived the launcher's Close and its start's answer", s.id)
	}
}

// A runner that moves itself out of its own process group, where a signal to
// that group misses it, and never ends by itself, is still ended by Close's
// kill, which returns with it reaped.
func TestARunnerThatLeavesItsGroupIsEndedByClose(t *testing.T) {
	d := NewDirectLauncher(runnerPath, locushomes.Folder(t.TempDir()))
	t.Cleanup(d.Close)
	// It joins a group the test makes for it, says so, and waits until it is
	// ended.
	group := directchildtest.Group(t)
	script := "import os, signal, sys\nos.setpgid(0, int(sys.argv[1]))\nos.write(3, b'moved\\n')\nwhile True:\n    signal.pause()\n"
	sp, err := d.Spawn(protocol.Request{Argv: []string{"python3", "-c", script, strconv.Itoa(group)}})
	if err != nil {
		t.Fatal(err)
	}
	s := sp.(*directSpawn)
	// Ended, if the launcher left it running, by a kill that signals
	// nothing once it is reaped.
	t.Cleanup(s.child.Kill)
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
	if pgid, err := syscall.Getpgid(s.child.Pid()); err != nil || pgid != group {
		t.Fatalf("the runner's group is %d (%v); the helper's is %d", pgid, err, group)
	}
	closed := make(chan struct{})
	go func() { d.Close(); close(closed) }()
	select {
	case <-closed:
	case <-time.After(bounded):
		t.Fatalf("Close did not return within %v with a runner out of its group", bounded)
	}
	select {
	case <-s.child.Done():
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

// A runner whose standard error a process outside its group holds open is
// told exited all the same, once its streams have waited
// directchild.PipeBound past its exit, where the process it left would hold
// them for 20 s.
func TestADirectRunnerWhoseStreamOutlivesItsGroupIsToldExitedWithinItsBound(t *testing.T) {
	d := NewDirectLauncher(runnerPath, locushomes.Folder(t.TempDir()))
	t.Cleanup(d.Close)
	// The process it leaves writes its pid once it has left the group, and
	// only then does the runner say it and exit.
	script := `setsid sh -c 'echo $$ >"$HOME/left"; exec sleep 20' & ` +
		`while [ ! -s "$HOME/left" ]; do sleep 0.01; done; cat "$HOME/left" >&2; exit 0`
	sp, err := d.Spawn(protocol.Request{Argv: []string{"/bin/sh", "-c", script}})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	start := time.Now()
	for {
		e, err := sp.Next(ctx)
		if err != nil {
			t.Fatalf("the runner's exit was not told: %v", err)
		}
		if e.Kind == keeperclient.EventData {
			// The process it left, ended by its own pid through a handle
			// taken while it runs, so no later process of that number.
			if pid, err := strconv.Atoi(strings.TrimSpace(string(e.Data))); err == nil && pid > 1 {
				if p, err := os.FindProcess(pid); err == nil {
					t.Cleanup(func() { _ = p.Kill() })
				}
			}
			sp.Taken()
		}
		if e.Kind == keeperclient.EventExited {
			if e.Exit.Code == nil || *e.Exit.Code != 0 {
				t.Fatalf("the runner ended %+v", e.Exit)
			}
			break
		}
	}
	if took := time.Since(start); took < directchild.PipeBound || took > directchild.PipeBound+5*time.Second {
		t.Fatalf("the runner was told exited after %v; its streams' bound is %v", took, directchild.PipeBound)
	}
}

// The launcher answers its pool's size as its own small number, not the
// image's range: a suite on it keeps no more runners than that at once.
func TestTheDirectLaunchersPoolIsItsOwnSmallNumber(t *testing.T) {
	d := NewDirectLauncher(runnerPath, locushomes.Folder(t.TempDir()))
	t.Cleanup(d.Close)
	reply, err := d.Ask(context.Background(), protocol.Request{Type: protocol.TypePool, ID: "p", Pool: RunnerPool})
	whole := locusroles.Runtime.LastUID - locusroles.Runtime.FirstUID + 1
	if want := protocol.NewPoolReply("p", RunnerPool, DirectRunners, DirectRunners, 0); err != nil || reply != want || DirectRunners != 8 || DirectRunners >= whole {
		t.Fatalf("the pool answered %+v, %v; want %+v, its own 8, fewer than the image's %d", reply, err, want, whole)
	}
}
