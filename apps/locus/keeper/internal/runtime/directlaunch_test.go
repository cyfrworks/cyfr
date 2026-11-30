// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"testing"
	"time"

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
