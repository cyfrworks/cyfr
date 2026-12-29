// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"reflect"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// A run on the checkout's runner, through its handle and relay: the runner
// is placed warm, attaches, is assigned run for the athanor, attaches to
// CYFR, fetches its reagent and completes clean through its relay, and
// its place is made warm again, still the athanor's, before its owner hears
// the completion. A release ends it: its channel's close, its exit and its
// release, each told once, in that order.
func TestARunOnTheRealRunnerCompletesThroughItsHandleAndRelay(t *testing.T) {
	r := newRig(t)
	h := r.start()
	r.until(h, RunnerPlaced)
	r.until(h, RunnerReady)
	a := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) {
		o.Input = []byte(`{"function":"compute","args":{"input":"hello"}}`)
	})
	if err := h.Assign(r.work(a)); err != nil {
		t.Fatalf("the assign: %v", err)
	}
	done := r.until(h, RunnerMessage)
	complete, ok := done.Message.(runnerwire.Complete)
	if !ok || !complete.Clean || complete.ExecutionID != a.Assignment.ExecutionID || done.Err != nil {
		t.Fatalf("the runner told %#v, %v", done.Message, done.Err)
	}
	if got, want := r.keeper.placeKinds(), []string{"run " + a.Assignment.AthanorID, "warm " + a.Assignment.AthanorID}; !reflect.DeepEqual(got, want) {
		t.Fatalf("the place was assigned %v; want %v", got, want)
	}
	for _, op := range []string{"attach", "fetch_artifact", "complete"} {
		if len(r.host.Requests(op)) != 1 {
			t.Fatalf("CYFR saw %d %s calls; every call it saw: %v", len(r.host.Requests(op)), op, r.host.Requests(""))
		}
	}
	output := r.host.Requests("complete")[0].Args["outcome"].(map[string]any)["output"]
	if output != "hello" {
		t.Fatalf("the run's output %v", output)
	}
	if info := h.Info(); info.PID <= 0 || info.ID != h.ID() {
		t.Fatalf("the handle's info %+v", info)
	}
	h.Release(1_000)
	r.until(h, RunnerClosed)
	r.until(h, RunnerExited)
	r.until(h, RunnerReleased)
	<-h.Done()
	r.settle(200 * time.Millisecond)
	r.toldExactly(h, "placed", "ready", "message", "closed", "exited", "released")
	if held := r.count.Held(); held != 0 {
		t.Fatalf("the count holds %d bytes once every answer was written", held)
	}
}

// A runner that completed clean takes its athanor's next subtree: the
// relay is bound to the new attempt, and the run completes.
func TestAKeptRunnerRunsItsAthanorsNextSubtree(t *testing.T) {
	r := newRig(t)
	h := r.start()
	echo := reagent(t, "echo.wasm")
	for i := range 2 {
		a := r.attempt(echo)
		if err := h.Assign(r.work(a)); err != nil {
			t.Fatalf("assign %d: %v", i, err)
		}
		if m := r.until(h, RunnerMessage); !m.Message.(runnerwire.Complete).Clean {
			t.Fatalf("run %d completed %#v", i, m.Message)
		}
	}
	if n := len(r.host.Requests("complete")); n != 2 {
		t.Fatalf("CYFR saw %d completions", n)
	}
}

// A runner that dies mid-run is told once, its channel's close then its
// exit, and its release follows its owner's.
func TestARunnersDeathIsToldOnceAfterItsLastFrames(t *testing.T) {
	r := newRig(t)
	h := r.start()
	a := r.attempt(reagent(t, "spin.wasm"))
	if err := h.Assign(r.work(a)); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return len(r.host.Requests("fetch_artifact")) == 1 })
	signalRunner(t, h, syscall.SIGKILL)
	r.until(h, RunnerClosed)
	exited := r.until(h, RunnerExited)
	if exited.Exit.Signal == nil || *exited.Exit.Signal != "SIGKILL" {
		t.Fatalf("the exit %+v", exited.Exit)
	}
	r.settle(500 * time.Millisecond)
	h.Release(0)
	r.until(h, RunnerReleased)
	r.toldExactly(h, "placed", "ready", "closed", "exited", "released")
}

// A close CYFR holds past the assignment's deadline and the grace is ended
// by the watch: the runner is told watched, logged by its id and its
// execution alone, and released with no grace.
func TestTheWatchReleasesARunnerThatHoldsItsSubtreePastItsDeadline(t *testing.T) {
	r := newRig(t)
	held := make(chan struct{})
	t.Cleanup(func() { close(held) })
	r.host.Answer("complete", runtimetest.Hold(held, runtimetest.Ok(true)))
	h := r.start(func(o *HandleOptions) { o.WatchdogGrace = 500 * time.Millisecond })
	a := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) { o.Timeout = time.Second })
	if err := h.Assign(r.work(a)); err != nil {
		t.Fatal(err)
	}
	watched := r.until(h, RunnerWatched)
	if watched.ExecutionID != a.Assignment.ExecutionID {
		t.Fatalf("watched %q", watched.ExecutionID)
	}
	if !r.log.has(fmt.Sprintf("runner %s holds %s 500 ms past its deadline, and is released", h.ID(), a.Assignment.ExecutionID)) {
		t.Fatalf("the watch's line; the log: %v", r.log.all())
	}
	r.until(h, RunnerExited)
	r.until(h, RunnerReleased)
	r.toldExactly(h, "placed", "ready", "watched", "closed", "exited", "released")
}

// The watch ends with its hold, however it ended: a runner that completed
// before its deadline is never watched.
func TestTheWatchLeavesARunnerWhoseHoldEndedAlone(t *testing.T) {
	r := newRig(t)
	h := r.start(func(o *HandleOptions) { o.WatchdogGrace = 200 * time.Millisecond })
	a := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) { o.Timeout = 2 * time.Second })
	if err := h.Assign(r.work(a)); err != nil {
		t.Fatal(err)
	}
	r.until(h, RunnerMessage)
	r.settle(3 * time.Second)
	r.toldExactly(h, "placed", "ready", "message")
}

// A runner whose control channel ends while it lives is told closed, and
// its exit only once it is released.
func TestARunnerWhoseControlChannelEndsIsToldClosed(t *testing.T) {
	r := newRig(t)
	h := r.start(fakeRunner("exec 3>&-; exec sleep 60"))
	r.until(h, RunnerClosed)
	r.settle(300 * time.Millisecond)
	if r.told(h, RunnerExited) != 0 {
		t.Fatal("an exit was told while the runner lived")
	}
	h.Release(0)
	r.until(h, RunnerExited)
	r.until(h, RunnerReleased)
}

// A control write that fails beside a live runner, one that reads nothing
// of its channel, fails the assign as one that may have arrived, never as
// unsent, and fails the runner once.
func TestAControlWriteThatFailsBesideALiveRunnerFailsItOnce(t *testing.T) {
	r := newRig(t)
	h := r.start(fakeRunner("exec sleep 60"))
	r.until(h, RunnerReady)
	a := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) {
		o.Input = []byte(`{"function":"compute","args":{"input":"` + strings.Repeat("a", 8<<20) + `"}}`)
	})
	w := r.work(a)
	w.Deadline = time.Now().Add(30 * time.Second)
	err := h.Assign(w)
	var unsent *Unsent
	if err == nil || errors.As(err, &unsent) || !errors.Is(err, os.ErrDeadlineExceeded) {
		t.Fatalf("an assign whose write failed answered %v", err)
	}
	r.until(h, RunnerFailed)
	h.CancelChild(a.Assignment.ExecutionID)
	r.settle(300 * time.Millisecond)
	h.Release(0)
	r.until(h, RunnerReleased)
	r.toldExactly(h, "placed", "ready", "failed", "closed", "exited", "released")
}

// A relay the runner closes ends quietly, as the runner's own end; the next
// assign reaches no runner.
func TestARelayTheRunnerClosesEndsQuietly(t *testing.T) {
	r := newRig(t)
	h := r.start(fakeRunner("exec 4>&-; exec sleep 60"))
	r.until(h, RunnerReady)
	err := waitAssign(t, h, r.work(r.attempt(reagent(t, "echo.wasm"))), "relay closed")
	if err != nil {
		t.Fatal(err)
	}
	r.toldExactly(h, "placed", "ready")
}

// waitAssign assigns until the handle answers unsent for reason, bounded:
// the relay's end reaches the handle after its attach.
func waitAssign(t *testing.T, h *Handle, w Work, reason string) error {
	t.Helper()
	deadline := time.Now().Add(bounded)
	for {
		err := h.Assign(w)
		var unsent *Unsent
		if errors.As(err, &unsent) && unsent.Reason == reason {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("the assign answered %v, never unsent for %s", err, reason)
		}
		time.Sleep(20 * time.Millisecond) // sleep-ok: a bounded poll for the relay's end, which only the next assign shows
	}
}

// A relay that ends abnormally (a runner that writes on it before its
// assignment) fails a runner still running.
func TestARelayThatEndsAbnormallyFailsTheRunner(t *testing.T) {
	r := newRig(t)
	h := r.start(fakeRunner(`printf '\000\000\000\002{}' >&4; exec sleep 60`))
	failed := r.until(h, RunnerFailed)
	if !strings.Contains(failed.Err.Error(), "relay") {
		t.Fatalf("failed for %v", failed.Err)
	}
	if !r.log.has("wrote on its relay before its assignment") {
		t.Fatalf("the log: %v", r.log.all())
	}
}

// The keeper's channel lost fails the runner, and its handle ends.
func TestTheKeepersChannelLostEndsTheHandle(t *testing.T) {
	r := newRig(t)
	h := r.start()
	r.until(h, RunnerReady)
	r.keeper.last().inject(keeperclient.Event{Kind: keeperclient.EventChannelLost})
	failed := r.until(h, RunnerFailed)
	if !errors.Is(failed.Err, keeperclient.ErrChannelLost) {
		t.Fatalf("failed for %v", failed.Err)
	}
	select {
	case <-h.Done():
	case <-time.After(bounded):
		t.Fatal("the handle went on")
	}
}

// The role's end ends every runner it started.
func TestTheRolesEndEndsEveryRunner(t *testing.T) {
	r := newRig(t)
	h1, h2 := r.start(), r.start()
	r.until(h1, RunnerReady)
	r.until(h2, RunnerReady)
	pids := []int{h1.Info().PID, h2.Info().PID}
	r.launcher.Close()
	for _, h := range []*Handle{h1, h2} {
		r.until(h, RunnerExited)
		r.until(h, RunnerReleased)
	}
	for _, pid := range pids {
		if syscall.Kill(pid, 0) == nil {
			t.Fatalf("runner %d outlived the role", pid)
		}
	}
}

// A handle that fails (its own panic, here as its runner's channel closes)
// has its runner released with no grace, child and all, and its release
// still told; the panic's value is never told or logged.
func TestAHandlesPanicReleasesItsRunnerChildAndAll(t *testing.T) {
	r := newRig(t)
	pidFile := t.TempDir() + "/child"
	panicked := false
	owner := func(e HandleEvent) {
		if e.Kind == RunnerClosed && !panicked {
			panicked = true
			panic("secret-in-the-panic")
		}
		r.heard.Put(e)
	}
	h := r.start(fakeRunner("sleep 60 3>&- 4>&- & echo $! > "+pidFile+"; exec 3>&-; exec sleep 60"), func(o *HandleOptions) { o.Owner = owner })
	failed := r.until(h, RunnerFailed)
	if strings.Contains(failed.Err.Error(), "secret") || r.log.has("secret") {
		t.Fatal("the panic's value was told or logged")
	}
	r.until(h, RunnerReleased)
	child, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatal(err)
	}
	pid, _ := strconv.Atoi(strings.TrimSpace(string(child)))
	waitFor(t, func() bool { return syscall.Kill(pid, 0) != nil })
}

// A place the keeper refuses leaves nothing of the runner, and an assign
// reaches no runner, naming the keeper's refusal.
func TestAPlaceTheKeeperRefusesLeavesNothing(t *testing.T) {
	r := newRig(t)
	r.keeper.refusePlace = &keeperclient.Refusal{Code: "no_memory"}
	h := r.start()
	if refused := r.until(h, RunnerRefused); refused.ReleaseFollows {
		t.Fatal("a refused place said a release follows")
	}
	err := h.Assign(r.work(r.attempt(reagent(t, "echo.wasm"))))
	var unsent *Unsent
	if !errors.As(err, &unsent) || unsent.Reason != "refused: no_memory" {
		t.Fatalf("the assign answered %v", err)
	}
	h.Release(0)
	<-h.Done()
}

// An assign the keeper leaves unanswered reaches no runner, within the
// assign's own wait; one the keeper answers past the start's deadline
// reaches none either.
func TestAnAssignTheKeeperDoesNotApplyInTimeIsUnsent(t *testing.T) {
	r := newRig(t)
	h := r.start()
	r.until(h, RunnerReady)
	r.keeper.holdAssigns = true
	started := time.Now()
	err := h.Assign(r.work(r.attempt(reagent(t, "echo.wasm"))))
	var unsent *Unsent
	if !errors.As(err, &unsent) || unsent.Reason != "assign: timeout" || time.Since(started) > assignWait+2*time.Second {
		t.Fatalf("an unanswered assign answered %v after %v", err, time.Since(started))
	}
	r.keeper.holdAssigns, r.keeper.lateAssigns = false, 300*time.Millisecond
	w := r.work(r.attempt(reagent(t, "echo.wasm")))
	w.Deadline = time.Now().Add(100 * time.Millisecond)
	if err := h.Assign(w); !errors.As(err, &unsent) || unsent.Reason != "past_deadline" {
		t.Fatalf("an assign applied past its deadline answered %v", err)
	}
	if len(r.host.Requests("attach")) != 0 {
		t.Fatal("an unsent assign reached the runner")
	}
}

// eventLine is an event frame a fake runner writes.
func eventLine(t *testing.T, e runnerwire.Event) string {
	line, err := runnerwire.Encode(e)
	if err != nil {
		t.Fatal(err)
	}
	return string(line)
}

// A runner's events are forwarded only when every execution they name is
// of the subtree it holds or held last, one naming none only while it holds
// one, and only within its budget; the rest are dropped and counted, the
// first logged as it is dropped.
func TestARunnersEventsAreForwardedForItsSubtreeWithinItsBudget(t *testing.T) {
	r := newRig(t)
	a := r.attempt(reagent(t, "echo.wasm"))
	mine := runnerwire.Event{Name: "engine.authority_entered", Metadata: map[string]any{
		"execution_id": a.Assignment.ExecutionID, "reference": "r:local.x:0.1.0"}}
	other := runnerwire.Event{Name: "engine.authority_entered", Metadata: map[string]any{
		"execution_id": "exec_elsewhere", "reference": "r:local.x:0.1.0"}}
	lines := strings.Repeat(eventLine(t, mine), runnerwire.EventBurst+3) + eventLine(t, other)
	file := t.TempDir() + "/events"
	if err := os.WriteFile(file, []byte(lines), 0o644); err != nil {
		t.Fatal(err)
	}
	script := "head -n 1 <&3 >/dev/null; cat " + file + " >&3; exec sleep 60"
	// The budget's clock stands still: however long the lines take to be
	// read, none of it comes back.
	began := time.Now()
	h := r.start(fakeRunner(script), func(o *HandleOptions) { o.Clock = func() time.Time { return began } })
	r.until(h, RunnerReady)
	if err := h.Assign(r.work(a)); err != nil {
		t.Fatal(err)
	}
	waitFor(t, func() bool { return r.log.has("an event was dropped") })
	r.settle(300 * time.Millisecond)
	if n := len(r.forwarded.Take()); n != runnerwire.EventBurst {
		t.Fatalf("%d events forwarded; the budget's burst is %d", n, runnerwire.EventBurst)
	}
	h.Release(0)
	r.until(h, RunnerReleased)
	if !r.log.has(fmt.Sprintf("runner %s: 4 of its events were dropped, 1 not of a subtree it held and 3 past its budget", h.ID())) {
		t.Fatalf("the drops' count; the log: %v", r.log.all())
	}
}

// vouched is a runner of a's work, of a home that locus welcomed, that says what says
// has: what it must have heard of the service since is the Locus's word for each of
// words, an attempt with its key, in their order and nothing more.
func (r *rig) vouched(t *testing.T, a runtimetest.Attempt, says, words []runnerwire.Message) {
	t.Helper()
	locus, o := locushomes.NewIdentity("loc_a", [32]byte{1}), openingOf(t, r.host)
	o.signs = locus.Sign
	written := func(m runnerwire.Message) string {
		line, err := runnerwire.Encode(m)
		if err != nil {
			t.Fatal(err)
		}
		return string(line)
	}
	var lines strings.Builder
	for _, m := range says {
		lines.WriteString(written(m))
	}
	dir := t.TempDir()
	if err := os.WriteFile(dir+"/says", []byte(lines.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	h := r.start(fakeRunner("head -n 1 <&3 >/dev/null; cat " + dir + "/says >&3; exec cat <&3 >" + dir + "/heard"))
	r.until(h, RunnerReady)
	if err := h.Assign(r.work(a)); err != nil {
		t.Fatal(err)
	}
	want := ""
	for _, m := range words {
		of := m.(runnerwire.Recipient)
		said, err := recipient.RunnerStatement(of.PublicKey, recipient.Runner{Athanor: a.Assignment.AthanorID, Execution: of.ExecutionID, Attempt: of.Attempt,
			Generation: uint64(o.Of.Generation), Service: testService, Boot: testBoot, Runner: h.ID()})
		if err != nil {
			t.Fatal(err)
		}
		want += written(runnerwire.Vouched{ExecutionID: of.ExecutionID, Attempt: of.Attempt, Signature: locus.Sign(said)})
	}
	var heard []byte
	waitFor(t, func() bool { heard, _ = os.ReadFile(dir + "/heard"); return len(heard) >= len(want) })
	r.settle(100 * time.Millisecond)
	if heard, _ = os.ReadFile(dir + "/heard"); string(heard) != want {
		t.Fatalf("it heard\n%swant\n%s", heard, want)
	}
	h.Release(0)
	r.until(h, RunnerReleased)
}

// drawn is the public halves of n key pairs.
func drawn(t *testing.T, n int) (keys []string) {
	t.Helper()
	for range n {
		own, err := recipient.Draw()
		if err != nil {
			t.Fatal(err)
		}
		keys = append(keys, own.Public())
	}
	return keys
}

// A runner is given the Locus's word for the key it drew for an attempt that it
// holds, its root or a child it said it started, and each is one attempt's: what is
// signed is what the service itself knows of the runner and its work. An attempt it
// does not hold, one of another home's and a second key for one are answered
// nothing, and the runner goes on.
func TestARunnersKeyIsVouchedForItsOwnAttemptsAlone(t *testing.T) {
	r := newRig(t)
	a := r.attempt(reagent(t, "echo.wasm"))
	root, attempt := a.Assignment.ExecutionID, a.Assignment.Attempt
	child, childs := r.host.ID("exec_child"), r.host.ID("att_child")
	keys := drawn(t, 3)
	ofRoot := runnerwire.Recipient{ExecutionID: root, Attempt: attempt, PublicKey: keys[0]}
	ofChild := runnerwire.Recipient{ExecutionID: child, Attempt: childs, PublicKey: keys[1]}
	r.vouched(t, a, []runnerwire.Message{
		ofChild, // it said nothing of it yet
		ofRoot,
		runnerwire.Child{ExecutionID: child, Attempt: childs},
		runnerwire.Child{ExecutionID: "bbbbbbbbbbbbbbbb/exec_1", Attempt: "bbbbbbbbbbbbbbbb/att_1"},
		ofChild,
		runnerwire.Recipient{ExecutionID: root, Attempt: childs, PublicKey: keys[2]},
		runnerwire.Recipient{ExecutionID: r.host.ID("exec_elsewhere"), Attempt: attempt, PublicKey: keys[2]},
		runnerwire.Recipient{ExecutionID: "bbbbbbbbbbbbbbbb/exec_1", Attempt: "bbbbbbbbbbbbbbbb/att_1", PublicKey: keys[2]},
		runnerwire.Recipient{ExecutionID: root, Attempt: attempt, PublicKey: keys[2]},
		ofRoot,
	}, []runnerwire.Message{ofRoot, ofChild, ofRoot})
	for _, why := range []string{"for an attempt it does not hold", "for a second key of one attempt"} {
		if !r.log.has(why) {
			t.Errorf("the log says nothing of an ask %s: %v", why, r.log.all())
		}
	}
}

// What a runner says of its children is its own word. It puts no other attempt in
// the place of one it holds, its root's above all, and as many of another home's as
// one report could name leave a child of its own the room it has.
func TestARunnersWordPutsNoAttemptInTheWayOfItsOwn(t *testing.T) {
	const theirs = "bbbbbbbbbbbbbbbb/"
	r := newRig(t)
	for name, named := range map[string]func(nth string) runnerwire.Child{
		"both another home's": func(nth string) runnerwire.Child {
			return runnerwire.Child{ExecutionID: theirs + "exec_" + nth, Attempt: theirs + "att_1"}
		},
		"its execution another's": func(nth string) runnerwire.Child {
			return runnerwire.Child{ExecutionID: theirs + "exec_" + nth, Attempt: r.host.ID("att_1")}
		},
		"its attempt another's": func(nth string) runnerwire.Child {
			return runnerwire.Child{ExecutionID: r.host.ID("exec_" + nth), Attempt: theirs + "att_1"}
		},
		"its execution of no home's": func(nth string) runnerwire.Child {
			return runnerwire.Child{ExecutionID: "exec_" + nth, Attempt: r.host.ID("att_1")}
		},
	} {
		t.Run(name, func(t *testing.T) {
			a := r.attempt(reagent(t, "echo.wasm"))
			root, attempt := a.Assignment.ExecutionID, a.Assignment.Attempt
			child, childs, other := r.host.ID("exec_child"), r.host.ID("att_child"), r.host.ID("att_other")
			keys := drawn(t, 3)
			ofRoot := runnerwire.Recipient{ExecutionID: root, Attempt: attempt, PublicKey: keys[0]}
			ofChild := runnerwire.Recipient{ExecutionID: child, Attempt: childs, PublicKey: keys[1]}
			says := []runnerwire.Message{
				runnerwire.Child{ExecutionID: root, Attempt: other},
				runnerwire.Recipient{ExecutionID: root, Attempt: other, PublicKey: keys[2]},
			}
			for i := range workerwire.MaxReportAttempts {
				says = append(says, named(strconv.Itoa(i)))
			}
			says = append(says,
				runnerwire.Child{ExecutionID: child, Attempt: childs},
				runnerwire.Child{ExecutionID: child, Attempt: other},
				runnerwire.Recipient{ExecutionID: child, Attempt: other, PublicKey: keys[2]},
				ofChild, ofRoot)
			r.vouched(t, a, says, []runnerwire.Message{ofChild, ofRoot})
		})
	}
}

// A line that is no frame, or a frame the runner may not send, fails the
// runner as a protocol failure, as does a line past the bound before its
// newline.
func TestAControlLineThatIsNoRunnerFrameFailsTheRunner(t *testing.T) {
	for _, c := range []struct{ name, script string }{
		{"not json", `printf 'not json\n' >&3; exec sleep 60`},
		{"a service's frame", `printf '{"v":1,"type":"cancel_child","execution_id":"exec_x"}\n' >&3; exec sleep 60`},
		{"past the bound", fmt.Sprintf(`head -c %d /dev/zero | tr '\0' a >&3; exec sleep 60`, runnerwire.MaxLineBytes+1)},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newRig(t)
			h := r.start(fakeRunner(c.script))
			if failed := r.until(h, RunnerFailed); !strings.Contains(failed.Err.Error(), "protocol") {
				t.Fatalf("failed for %v", failed.Err)
			}
		})
	}
}

// No key, assignment token or input reaches a log line, a told error or a
// formatted value, through a run and its end.
func TestNoKeyTokenOrInputReachesALogOrAnError(t *testing.T) {
	r := newRig(t)
	h := r.start()
	secret := "input-" + strconv.FormatInt(time.Now().UnixNano(), 36)
	a := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) {
		o.Input = []byte(`{"function":"compute","args":{"input":"` + secret + `"}}`)
	})
	w := r.work(a)
	if err := h.Assign(w); err != nil {
		t.Fatal(err)
	}
	r.until(h, RunnerMessage)
	h.Release(0)
	r.until(h, RunnerReleased)
	var said bytes.Buffer
	for _, line := range r.log.all() {
		said.WriteString(line + "\n")
	}
	for _, e := range r.seen {
		fmt.Fprintf(&said, "%v %+v %#v %s\n", e, e, e, e)
		if e.Err != nil {
			said.WriteString(e.Err.Error() + "\n")
		}
	}
	fmt.Fprintf(&said, "%v %+v %#v %s %v\n", w, w, w, w, h)
	for _, part := range append(runtimetest.Secrets(a), secret, a.Assignment.Token) {
		if strings.Contains(said.String(), part) {
			t.Fatalf("a secret reached what the service says: %q", part)
		}
	}
}

// An exit the keeper tells while the runner's control channel is still
// open is held until the channel closes, so the frames the runner wrote
// before it ended reach its owner first, and no longer than the drain's
// bound.
func TestAnExitToldBeforeTheControlChannelClosesIsHeldForIt(t *testing.T) {
	r := newRig(t)
	h := r.start(fakeRunner("exec sleep 60"))
	r.until(h, RunnerReady)
	code := 0
	early := keeperclient.Event{Kind: keeperclient.EventExited, Exit: protocolExited(&code)}
	r.keeper.last().inject(early)
	r.settle(controlDrain / 2)
	if r.told(h, RunnerExited) != 0 {
		t.Fatal("an exit was told while the control channel was open")
	}
	r.until(h, RunnerExited)
	h.Release(0)
	r.until(h, RunnerReleased)

	h = r.start(fakeRunner("exec sleep 60"))
	r.until(h, RunnerReady)
	r.keeper.last().inject(early)
	signalRunner(t, h, syscall.SIGKILL)
	r.until(h, RunnerClosed)
	r.until(h, RunnerExited)
	// The runner's own exit, the keeper's second word here, may follow.
	if got := r.history(h); len(got) < 4 || !reflect.DeepEqual(got[:4], []string{"placed", "ready", "closed", "exited"}) {
		t.Fatalf("the held exit came out of its place: %v", got)
	}
	h.Release(0)
	r.until(h, RunnerReleased)
}

// A runner's own lines are logged under its id, each quoted, so none ends
// the service's line or makes another.
func TestARunnersLinesAreLoggedQuoted(t *testing.T) {
	r := newRig(t)
	h := r.start(fakeRunner(`printf 'one\033[31m\n[Locus] error: forged\n' >&2; exec sleep 60`))
	r.until(h, RunnerReady)
	waitFor(t, func() bool { return r.log.has("forged") })
	for _, line := range r.log.all() {
		if strings.HasPrefix(line, "[Locus]") || strings.Contains(line, "\x1b") {
			t.Fatalf("a runner's line was logged as it came: %q", line)
		}
	}
	if !r.log.has(`info: runner ` + h.ID() + `: "[Locus] error: forged"`) {
		t.Fatalf("the log: %q", r.log.all())
	}
}

// isClean is whether m is a clean complete.
func isClean(m runnerwire.Message) bool {
	complete, ok := m.(runnerwire.Complete)
	return ok && complete.Clean
}

// writeThenPanic is a spawn whose control writes are written whole, then
// panic, as any fault on the handle's goroutine past a write would.
type writeThenPanic struct {
	Spawn
	wrote *atomic.Bool
}

func (s writeThenPanic) Write(ctx context.Context, stream byte, data []byte) error {
	err := s.Spawn.Write(ctx, stream, data)
	if stream == frame.StreamControl && err == nil {
		s.wrote.Store(true)
		panic("past the write")
	}
	return err
}

type panickingWrites struct {
	*scriptedKeeper
	wrote *atomic.Bool
}

func (k panickingWrites) Spawn(req protocol.Request) (Spawn, error) {
	s, err := k.scriptedKeeper.Spawn(req)
	if err != nil {
		return nil, err
	}
	return writeThenPanic{Spawn: s, wrote: k.wrote}, nil
}

// A handle that dies holding an assign answers that its handle failed,
// never that the work reached no runner: a line written whole before its
// panic, or one whose write may have arrived, may have been read, and an
// attempt the runner read never goes to another.
func TestAHandleThatDiesHoldingAnAssignAnswersItFailedNeverUnsent(t *testing.T) {
	t.Run("its line written whole", func(t *testing.T) {
		r := newRig(t)
		wrote := &atomic.Bool{}
		h := r.start(func(o *HandleOptions) { o.Keeper = panickingWrites{scriptedKeeper: r.keeper, wrote: wrote} })
		r.until(h, RunnerReady)
		err := h.Assign(r.work(r.attempt(reagent(t, "echo.wasm"))))
		if !wrote.Load() || !errors.Is(err, ErrHandleFailed) {
			t.Fatalf("an assign written whole before its handle died answered %v", err)
		}
		r.until(h, RunnerFailed)
		r.until(h, RunnerReleased)
	})
	t.Run("a write that may have arrived", func(t *testing.T) {
		r := newRig(t)
		h := r.start(fakeRunner("exec sleep 60"), func(o *HandleOptions) {
			o.Owner = func(e HandleEvent) {
				if e.Kind == RunnerFailed {
					panic("at the failure")
				}
				r.heard.Put(e)
			}
		})
		r.until(h, RunnerReady)
		a := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) {
			o.Input = []byte(`{"function":"compute","args":{"input":"` + strings.Repeat("a", 8<<20) + `"}}`)
		})
		if err := h.Assign(r.work(a)); !errors.Is(err, ErrHandleFailed) {
			t.Fatalf("an assign whose write may have arrived answered %v once its handle died", err)
		}
		r.until(h, RunnerReleased)
	})
}

// A handle that dies with its place made, before any spawn named it, drops
// the place: nothing of the runner is left at the keeper when it tells its
// release.
func TestAHandleThatDiesPlacedDropsItsPlace(t *testing.T) {
	r := newRig(t)
	h := r.start(func(o *HandleOptions) {
		o.Owner = func(e HandleEvent) {
			if e.Kind == RunnerPlaced {
				panic("at the place")
			}
			r.heard.Put(e)
		}
	})
	r.until(h, RunnerFailed)
	r.until(h, RunnerReleased)
	<-h.Done()
	if drops, spawns := r.keeper.dropped(); len(drops) != 1 || drops[0] != h.ID() || spawns != 0 {
		t.Fatalf("the handle told released with drops %v and %d spawns", drops, spawns)
	}
}

// A work no assign line carries reaches no runner and leaves its place as
// it was: the keeper is not asked to make the place the work's, and the
// next work is assigned as the first.
func TestAWorkNoLineCarriesLeavesThePlaceAsItWas(t *testing.T) {
	r := newRig(t)
	h := r.start()
	r.until(h, RunnerReady)
	big := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) {
		o.Input = []byte(`{"function":"compute","args":{"input":"` + strings.Repeat("a", runnerwire.MaxInputBytes) + `"}}`)
	})
	var unsent *Unsent
	if err := h.Assign(r.work(big)); !errors.As(err, &unsent) || unsent.Reason != "malformed" {
		t.Fatalf("a work no line carries answered %v", err)
	}
	if kinds := r.keeper.placeKinds(); len(kinds) != 0 {
		t.Fatalf("the place was assigned %v for a work no line carries", kinds)
	}
	if err := h.Assign(r.work(r.attempt(reagent(t, "echo.wasm")))); err != nil {
		t.Fatal(err)
	}
	if !isClean(r.until(h, RunnerMessage).Message) {
		t.Fatal("the next work did not complete")
	}
}

// A release whose grace is past what the keeper takes is sent with the
// longest grace it takes, so the runner is still released.
func TestAReleasePastTheKeepersGraceIsSentWithItsLongest(t *testing.T) {
	r := newRig(t)
	h := r.start(fakeRunner("exec sleep 60"))
	r.until(h, RunnerReady)
	h.Release(protocol.MaxGraceMs + 1)
	r.until(h, RunnerExited)
	r.until(h, RunnerReleased)
}

// Info answers within its bound whatever its handle waits on: here a
// failed handle waiting for a release the keeper holds.
func TestInfoAnswersWithinItsBoundWhateverItsHandleWaitsOn(t *testing.T) {
	r := newRig(t)
	r.keeper.holdReleases = true
	h := r.start(fakeRunner("exec sleep 60"), func(o *HandleOptions) {
		o.Owner = func(e HandleEvent) {
			if e.Kind == RunnerReady {
				panic("at the attach")
			}
			r.heard.Put(e)
		}
	})
	r.until(h, RunnerFailed)
	t.Cleanup(func() { r.keeper.last().Spawn.Release(0) })
	started := time.Now()
	answered := make(chan HandleInfo, 1)
	go func() { answered <- h.Info() }()
	select {
	case info := <-answered:
		if info.ID != h.ID() || info.PID != 0 || time.Since(started) < infoWait-time.Second {
			t.Fatalf("info %+v after %v", info, time.Since(started))
		}
	case <-time.After(infoWait + bounded):
		t.Fatal("info did not answer")
	}
}

// The watch ends with its hold however the runner's end came: at the
// exit's arrival, at its control channel's close, at its exit frame. None
// is watched past it.
func TestTheWatchEndsAtTheRunnersEndHoweverItCame(t *testing.T) {
	for _, c := range []struct {
		name, script string
		end          func(r *rig, h *Handle)
	}{
		{"the exit's arrival", "exec sleep 60", func(r *rig, h *Handle) {
			code := 0
			r.keeper.last().inject(keeperclient.Event{Kind: keeperclient.EventExited, Exit: protocolExited(&code)})
		}},
		{"the channel's close", "head -n 1 <&3 >/dev/null; exec 3>&-; exec sleep 60", func(r *rig, h *Handle) {
			r.until(h, RunnerClosed)
		}},
		{"an exit frame", "exec sleep 60", func(r *rig, h *Handle) {
			line, _ := runnerwire.Encode(runnerwire.Exit{Runner: h.ID(), Open: []string{}})
			r.keeper.last().inject(keeperclient.Event{Kind: keeperclient.EventData, Stream: frame.StreamControl, Data: line})
			r.until(h, RunnerMessage)
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newRig(t)
			h := r.start(fakeRunner(c.script), func(o *HandleOptions) { o.WatchdogGrace = 200 * time.Millisecond })
			r.until(h, RunnerReady)
			a := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) { o.Timeout = time.Second })
			if err := h.Assign(r.work(a)); err != nil {
				t.Fatal(err)
			}
			c.end(r, h)
			r.settle(2500 * time.Millisecond)
			if r.told(h, RunnerWatched) != 0 {
				t.Fatalf("the watch outlived %s: %v", c.name, r.history(h))
			}
		})
	}
}

// An assign's wait for the keeper ends by its start's deadline, so its
// caller hears the place was not made before it stops listening.
func TestAnAssignsWaitForTheKeeperEndsByItsDeadline(t *testing.T) {
	r := newRig(t)
	h := r.start()
	r.until(h, RunnerReady)
	r.keeper.holdAssigns = true
	w := r.work(r.attempt(reagent(t, "echo.wasm")))
	w.Deadline = time.Now().Add(300 * time.Millisecond)
	var unsent *Unsent
	if err := h.Assign(w); !errors.As(err, &unsent) || unsent.Reason != "assign: timeout" {
		t.Fatalf("an assign the keeper held past its deadline answered %v", err)
	}
}

// What a runner writes to its standard error as it ends is read to its end
// after it was reaped: here its owner takes nothing until the runner is
// gone, the first line read and the rest still in the pipe.
func TestADirectRunnersLastLinesAreReadAfterItIsReaped(t *testing.T) {
	d := NewDirectLauncher(runnerPath, locushomes.Folder(t.TempDir()))
	t.Cleanup(d.Close)
	// sleep-ok: the runner's own pause, so its first line is read alone before it writes the rest
	script := `printf 'the first line\n' >&2; sleep 0.2; i=0; while [ $i -lt 100 ]; do printf 'line %03d\n' $i >&2; i=$((i+1)); done; ` +
		`printf 'the last line\n' >&2; exec 3>&- 4>&-; exit 0`
	sp, err := d.Spawn(protocol.Request{Argv: []string{"/bin/sh", "-c", script}})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-sp.(*directSpawn).child.Done():
	case <-time.After(bounded):
		t.Fatalf("the runner was not reaped within %v", bounded)
	}
	ctx, cancel := context.WithTimeout(context.Background(), bounded)
	defer cancel()
	var stderr []byte
	for {
		e, err := sp.Next(ctx)
		if err != nil {
			t.Fatalf("the spawn ended (%v) before its exit; its standard error: %q", err, stderr)
		}
		if e.Kind == keeperclient.EventData && e.Stream == frame.StreamStderr {
			stderr = append(stderr, e.Data...)
		}
		sp.Taken()
		if e.Kind == keeperclient.EventExited {
			break
		}
	}
	if !bytes.HasSuffix(stderr, []byte("line 099\nthe last line\n")) {
		t.Fatalf("its standard error ended %q", stderr[max(len(stderr)-64, 0):])
	}
}

// opsOf are the operations of the calls CYFR saw, and nothing else of them.
func opsOf(requests []runtimetest.Request) []string {
	out := make([]string, len(requests))
	for i, r := range requests {
		out[i] = r.Op
	}
	return out
}

// signalRunner sends h's runner sig, and fails the test, sending nothing,
// where its handle answers no pid for it: Info answers 0 at its timeout
// and once the handle has ended, and syscall.Kill with 0 signals this test
// binary's whole process group.
func signalRunner(t *testing.T, h *Handle, sig syscall.Signal) {
	t.Helper()
	if err := signalPID(h.Info(), sig, syscall.Kill); err != nil {
		t.Fatal(err)
	}
}

// signalPID sends info's runner sig by kill, which it never calls with a
// pid that is not positive.
func signalPID(info HandleInfo, sig syscall.Signal, kill func(int, syscall.Signal) error) error {
	if info.PID <= 0 {
		return fmt.Errorf("runner %s has no pid to signal: its handle answered %d", info.ID, info.PID)
	}
	return kill(info.PID, sig)
}

// A runner whose handle answers no pid is not signalled, and the test is
// told which; one with its pid is signalled by it alone. The kill is a
// recorded stand-in: no pid here is a process.
func TestARunnerIsSignalledOnlyByAPositivePid(t *testing.T) {
	var sent []string
	record := func(pid int, sig syscall.Signal) error {
		sent = append(sent, fmt.Sprintf("%d %d", pid, sig))
		return nil
	}
	for _, pid := range []int{0, -1} {
		err := signalPID(HandleInfo{ID: "runner_x", PID: pid}, syscall.SIGKILL, record)
		if err == nil || err.Error() != fmt.Sprintf("runner runner_x has no pid to signal: its handle answered %d", pid) {
			t.Fatalf("pid %d: %v; sent %v", pid, err, sent)
		}
	}
	if err := signalPID(HandleInfo{ID: "runner_x", PID: 4242}, syscall.SIGKILL, record); err != nil {
		t.Fatal(err)
	}
	equal(t, "what was sent", sent, []string{fmt.Sprintf("4242 %d", syscall.SIGKILL)})
}
