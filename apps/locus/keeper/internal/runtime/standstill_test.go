// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// readsNothing starts a runner that is assigned a's work, asks its home for the
// largest answer there is and reads none of it, and then does what the shell's then
// says, $1 being the line that says that it is through, clean. Its owner is told by
// owner.
func (r *rig) readsNothing(a runtimetest.Attempt, then string, owner func(HandleEvent)) *Handle {
	r.t.Helper()
	const id = "runner_reads_nothing"
	r.host.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	channel, err := runnerwire.NewChannel(runnerwire.Runner, a.Assignment.Attempt)
	if err != nil {
		r.t.Fatal(err)
	}
	fields := (&relayRig{t: r.t, host: r.host, attempt: a}).fieldsOf(0, map[string]any{"runner": id})
	plain, err := wirejson.Write(workerwire.RequestBody("tool_call", map[string]any{"name": "t", "action": "read", "args": map[string]any{}}))
	if err != nil {
		r.t.Fatal(err)
	}
	sealed, err := workerauth.SealCall(a.Keys.Seal, workerauth.Body, fields, plain)
	if err != nil {
		r.t.Fatal(err)
	}
	header, err := workerauth.HostCallHeader(a.Keys.Call, fields, []byte(sealed))
	if err != nil {
		r.t.Fatal(err)
	}
	call, err := channel.Encode(runnerwire.Frame{Kind: runnerwire.KindHostCall, Attempt: a.Assignment.Attempt, Op: "tool_call", Header: header, Body: []byte(sealed)})
	if err != nil {
		r.t.Fatal(err)
	}
	through, err := runnerwire.Encode(runnerwire.Complete{ExecutionID: a.Assignment.ExecutionID, Clean: true})
	if err != nil {
		r.t.Fatal(err)
	}
	dir := r.t.TempDir()
	for name, data := range map[string][]byte{"call": call, "through": through} {
		if err := os.WriteFile(filepath.Join(dir, name), data, 0o600); err != nil {
			r.t.Fatal(err)
		}
	}
	return r.start(func(o *HandleOptions) {
		o.ID, o.Owner = id, owner
		o.Command = []string{"/bin/sh", "-c", "head -n 1 <&3 >/dev/null; cat " + dir + "/call >&4; sleep 1; " + then + "; exec sleep 600", "sh", dir + "/through"}
	})
}

// ends waits for h's end, and answers how long that took.
func ends(t *testing.T, h *Handle, within time.Duration) time.Duration {
	t.Helper()
	began := time.Now()
	select {
	case <-h.Done():
	case <-time.After(within):
		t.Fatalf("%v had not ended after %v", h, within)
	}
	return time.Since(began)
}

// A runner that says it is through and takes nothing of what came for it is given no
// other work: it has failed, once it had the time an order has, and it is gone when it
// is released.
func TestARunnerThatTakesNothingFailsAtItsNextWork(t *testing.T) {
	r := newRig(t)
	long := func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute }
	a := r.attempt([]byte("reagent"), long)
	h := r.readsNothing(a, `cat "$1" >&3`, r.heard.Put)
	if err := h.Assign(r.work(a)); err != nil {
		t.Fatal(err)
	}
	r.until(h, RunnerMessage)
	next := r.work(r.attempt([]byte("reagent"), long))
	next.Deadline = time.Now().Add(20 * time.Second)
	began := time.Now()
	if err := h.Assign(next); err == nil {
		t.Fatal("a runner that takes nothing was given work")
	}
	if took := time.Since(began); took > keeperclient.WriteBound+2*time.Second {
		t.Fatalf("its next work was refused after %v", took)
	}
	h.Release(0)
	ends(t, h, 5*time.Second)
}

// A handle that fails releases its runner, whatever that does not take.
func TestAHandleThatFailsReleasesARunnerThatTakesNothing(t *testing.T) {
	r := newRig(t)
	a := r.attempt([]byte("reagent"), func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute })
	failed := make(chan struct{})
	once := false
	h := r.readsNothing(a, "exec 3>&-", func(e HandleEvent) {
		if e.Kind == RunnerClosed && !once {
			once = true
			close(failed)
			panic("the handle's own failure")
		}
		r.heard.Put(e)
	})
	if err := h.Assign(r.work(a)); err != nil {
		t.Fatal(err)
	}
	<-failed
	ends(t, h, 5*time.Second)
}
