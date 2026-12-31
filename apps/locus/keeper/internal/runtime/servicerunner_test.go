// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"encoding/base64"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
)

// The service with the checkout's runner, and what its status and log say.

// A start for this boot runs a real runner, which reaches the host over the
// wire as the attempt it was given: attach, its reagent, its completion,
// each call naming its execution, the service and the boot; a clean
// completion is not reported.
func TestAStartRunsARealRunnerThatReachesTheHostAsItsAttempt(t *testing.T) {
	r := startService(t, realRunners)
	a := r.attempt(reagent(t, "echo.wasm"))
	r.started(a)
	r.waitUntil("the run's completion", func() bool { return len(r.host.Requests("complete")) == 1 })
	var ops []string
	for _, req := range r.host.Requests("") {
		if req.Op == "report_events" {
			continue
		}
		ops = append(ops, req.Op)
		if req.Fields["execution_id"] != a.Assignment.ExecutionID || req.Fields["boot"] != testBoot || req.Fields["service"] != testService {
			t.Fatalf("%s was made as %v", req.Op, req.Fields)
		}
	}
	equal(t, "the calls", ops, []string{"attach", "fetch_artifact", "complete"})
	r.waitUntil("nothing held", func() bool { return len(r.attempts()) == 0 })
	r.awaitReports()
	if got := r.reports(); len(got) != 0 {
		t.Fatalf("a closed attempt was reported: %v", got)
	}
}

// A kill stops a real runner whose run never returns: its exit is reported
// once, naming its attempt; the kill is ok again, and of an execution never
// here not_found.
func TestAKillStopsARealRunnerItsExitIsReportedOnceAndTheKillIsIdempotent(t *testing.T) {
	r := startService(t, realRunners)
	a := r.attempt(reagent(t, "spin.wasm"))
	r.started(a)
	r.waitUntil("the runner attached its attempt", func() bool { return len(r.host.Requests("attach")) == 1 })
	if status, answer := r.kill(a.Assignment.ExecutionID); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	equal(t, "the report's attempts", attemptsOf(r.report()), []string{a.Assignment.Attempt})
	r.waitUntil("nothing held", func() bool { return len(r.attempts()) == 0 })
	if status, answer := r.kill(a.Assignment.ExecutionID); status != 200 || answer != okAnswer {
		t.Fatalf("the kill again was answered %d %s", status, answer)
	}
	if status, answer := r.kill(r.host.ID("exec_never_here")); status != 200 || answer != notFoundAnswer {
		t.Fatalf("a kill of nothing was answered %d %s", status, answer)
	}
}

// A host call whose answer is lost taints the real runner that made it,
// which is never handed out again: its reagent's fetch answered with
// nothing that opens, the runner closes its attempt failed, its completion
// unclean, and the pool ends it; the completion is reported once, naming
// the attempt CYFR already closed, as every unclean completion is. The
// next start is run by a fresh runner.
func TestAHostCallWhoseAnswerIsLostTaintsTheRealRunnerWhichIsNeverHandedOutAgain(t *testing.T) {
	r := startService(t, realRunners)
	echo := reagent(t, "echo.wasm")
	r.host.Answer("fetch_artifact", runtimetest.Drop())
	lost := r.fresh()
	a := r.attempt(echo)
	r.started(a)
	r.waitUntil("the attempt's fail", func() bool { return len(r.host.Requests("fail")) == 1 })
	outcome, _ := r.host.Requests("fail")[0].Args["outcome"].(map[string]any)
	if sentence, _ := outcome["error"].(string); !strings.Contains(sentence, "could not be fetched") {
		t.Fatalf("the attempt failed with %v", outcome)
	}
	equal(t, "the runners that attached", attachRunners(r), []any{lost.ID()})
	r.waitUntil("the runner gone from the pool", func() bool { return r.stateOf(lost) == "" })
	equal(t, "the report's attempts", attemptsOf(r.report()), []string{a.Assignment.Attempt})
	r.host.Answer("fetch_artifact", runtimetest.Ok(base64.StdEncoding.EncodeToString(echo)))
	r.started(r.attempt(echo))
	r.waitUntil("the next run's completion", func() bool { return len(r.host.Requests("complete")) == 1 })
	runners := attachRunners(r)
	if len(runners) != 2 || runners[0] != lost.ID() || runners[1] == lost.ID() {
		t.Fatalf("the runners that attached: %v; the tainted one %s", runners, lost.ID())
	}
}

// A guest stopped at its timeout taints its real runner, which is ended
// with no process left: the runner stops the guest at its budget and fails
// its attempt, whose guest asked for nothing that could be in doubt, its
// completion unclean, and the pool ends it; the
// service's watch, its grace past the test, plays no part, and the
// completion is reported once, naming the attempt CYFR already closed.
func TestAGuestStoppedAtItsTimeoutTaintsItsRealRunnerAndNoProcessIsLeft(t *testing.T) {
	r := startService(t, realRunners, func(o *ServiceOptions) { o.WatchdogGrace = time.Hour })
	// The runner is taken before the attempt's deadline is set: it is
	// known by its process and its attach, never by a poll for its busy
	// moment, which ends at that deadline.
	stopped := r.fresh()
	pid := stopped.Info().PID
	if pid <= 0 {
		t.Fatalf("the fresh runner's process is %d", pid)
	}
	a := r.attempt(reagent(t, "spin.wasm"), func(o *runtimetest.AttemptOptions) { o.Timeout = 500 * time.Millisecond })
	r.started(a)
	r.waitUntil("the attempt's fail", func() bool { return len(r.host.Requests("fail")) == 1 })
	equal(t, "the runners that attached", attachRunners(r), []any{stopped.ID()})
	outcome, _ := r.host.Requests("fail")[0].Args["outcome"].(map[string]any)
	if outcome["abandoned"] != false {
		t.Fatalf("the attempt failed with %v", outcome)
	}
	r.waitUntil("the runner's process gone", func() bool { return syscall.Kill(pid, 0) != nil })
	r.waitUntil("the runner gone from the pool", func() bool { return r.stateOf(stopped) == "" })
	r.awaitReports()
	if got := r.host.Requests("complete"); len(got) != 0 {
		t.Fatalf("the stopped attempt completed: %v", got)
	}
	equal(t, "the report's attempts", attemptsOf(r.report()), []string{a.Assignment.Attempt})
}

// attachRunners are the runners each attach the host saw named, in order.
func attachRunners(r *serviceRig) []any {
	var out []any
	for _, req := range r.host.Requests("attach") {
		out = append(out, req.Fields["runner"])
	}
	return out
}

// A real runner's operator events reach its home in a batch, each on the
// runner control's roster (D7).
func TestARealRunnersEventsReachTheHostInABatch(t *testing.T) {
	r := startService(t, realRunners)
	r.started(r.attempt(reagent(t, "echo.wasm")))
	r.waitUntil("a batch of events", func() bool { return len(r.host.Requests("report_events")) > 0 })
	roster := map[string]bool{}
	for _, e := range runnerwire.Roster() {
		roster[e.Name] = true
	}
	for _, req := range r.host.Requests("report_events") {
		if req.Refused != "" {
			t.Fatalf("the batch was %+v", req)
		}
		for _, e := range req.Args["events"].([]any) {
			if name := e.(map[string]any)["name"].(string); !roster[name] {
				t.Fatalf("an event off the roster: %s", name)
			}
		}
	}
}

// The status is the service's state: its service and boot, every attempt
// it holds, its runners counted in the four states, no memory bound from a
// keeper that applies none, and no refusal.
func TestTheStatusIsTheServicesState(t *testing.T) {
	r := startService(t)
	r.fresh()
	st := r.status()
	if st["service"] != testService || st["boot"] != testBoot || len(st["attempts"].([]any)) != 0 ||
		st["memory_bytes"] != nil || st["refusal"] != nil {
		t.Fatalf("the status is %v", st)
	}
	runners := st["runners"].(map[string]any)
	if len(runners) != 4 || runners["busy"] == nil || runners["idle"] == nil || runners["tainted"] == nil || runners["fresh"] == nil {
		t.Fatalf("the runners counted are %v", runners)
	}
	a := r.attempt(reagent(t, "echo.wasm"))
	r.running(a)
	equal(t, "what the status holds", r.attempts(), []string{a.Assignment.Attempt})
}

// A keeper that refuses runners: the status names its reason and sentence,
// never what holds memory, and a start is refused 503 with the same reason
// and sentence, with no request of the host's.
func TestAKeeperThatRefusesRunnersIsNamedInTheStatusAndAStartIsRefusedWithIt(t *testing.T) {
	refusing := func(o *ServiceOptions) {
		o.Keeper.(*poolKeeper).set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: "memory_unavailable"} })
	}
	r := startService(t, refusing)
	var refusal map[string]any
	r.waitUntil("the refusal in the status", func() bool { refusal, _ = r.status()["refusal"].(map[string]any); return refusal != nil })
	message, _ := refusal["message"].(string)
	if refusal["reason"] != "memory_unavailable" || !strings.Contains(message, "writable-cgroups=true") || len(refusal) != 2 {
		t.Fatalf("the status's refusal is %v", refusal)
	}
	status, answer := r.start(r.attempt(reagent(t, "echo.wasm")))
	if want := `{"v":5,"error":"unavailable","message":"` + message + `","reason":"memory_unavailable"}`; status != 503 || answer != want {
		t.Fatalf("the start was answered %d %s", status, answer)
	}
	if seen := r.host.Requests(""); len(seen) != 0 {
		t.Fatalf("the host saw %v", seen)
	}
}

// A keeper that refuses every runner's place for room: the status names
// no_memory with its sentence and no held.
func TestAKeeperWithNoRoomForAnyRunnerIsNamedInTheStatus(t *testing.T) {
	noRoom := func(o *ServiceOptions) {
		o.Keeper.(*poolKeeper).set(func(k *poolKeeper) {
			k.refusePlace = &keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: &protocol.Held{Need: 41943040}}
		})
	}
	r := startService(t, noRoom)
	var refusal map[string]any
	r.waitUntil("the refusal in the status", func() bool { refusal, _ = r.status()["refusal"].(map[string]any); return refusal != nil })
	equal(t, "the status's refusal", refusal, map[string]any{"reason": "no_memory", "message": "cyfr-locus refused to start a runner (no_memory)"})
}

// Whatever order an assign's answer and its runner's first frames arrive
// in, the frames are read as if the assign had answered first: a runner
// that starts a child and exits as soon as it reads its assign is reported
// naming its root and its child.
func TestWhateverTheOrderOfAnAssignsAnswerAndItsRunnersFramesTheReportNamesItsChild(t *testing.T) {
	host := runtimetest.Start(t)
	child, _ := runnerwire.Encode(runnerwire.Child{ExecutionID: host.ID("exec_child"), Attempt: host.ID("att_child")})
	exit, _ := runnerwire.Encode(runnerwire.Exit{Runner: "RUNNER_ID", Open: []string{}})
	exitLine := strings.Replace(strings.TrimSuffix(string(exit), "\n"), "RUNNER_ID", `'"$RUNTIME_RUNNER_ID"'`, 1)
	for i := 0; i < 10; i++ {
		answering := func(o *ServiceOptions) {
			o.pool = func(po *PoolOptions) {
				po.Command = []string{"/bin/sh", "-c", `IFS= read -r line <&3
printf '%s' '` + strings.TrimSuffix(string(child), "\n") + `
` + exitLine + `
' >&3
exec sleep 600`}
			}
		}
		// Each round is a home of its own, by the ids of one.
		home := runtimetest.Start(t)
		home.Home = host.Home
		r := startServiceFor(t, home, answering)
		a := r.attempt(reagent(t, "echo.wasm"))
		r.started(a)
		got := attemptsOf(r.report())
		if !slices.Equal(sorted(got), sorted([]string{a.Assignment.Attempt, r.host.ID("att_child")})) {
			t.Fatalf("run %d: the report names %v", i, got)
		}
	}
}

// Nothing the service logs or answers carries a key, a token or an input:
// a run, its kill, its report and a refused start among them.
func TestNothingTheServiceLogsOrAnswersCarriesAKey(t *testing.T) {
	r := startService(t, realRunners)
	a := r.attempt(reagent(t, "spin.wasm"))
	var answers []string
	_, answer := r.start(a)
	answers = append(answers, answer)
	r.waitUntil("the runner attached", func() bool { return len(r.host.Requests("attach")) == 1 })
	_, answer = r.kill(a.Assignment.ExecutionID)
	answers = append(answers, answer)
	r.report()
	refused := r.attempt(reagent(t, "echo.wasm"), func(o *runtimetest.AttemptOptions) { o.Boot = "boot_other" })
	_, answer = r.start(refused)
	answers = append(answers, answer)
	said := strings.Join(append(r.log.all(), answers...), "\n")
	for _, secret := range append(append(runtimetest.Secrets(a), runtimetest.Secrets(refused)...), r.key.Secrets()...) {
		if strings.Contains(said, secret) {
			t.Fatal("the service said a key")
		}
	}
	for _, token := range []string{a.Assignment.Token, refused.Assignment.Token} {
		if strings.Contains(said, token) {
			t.Fatal("the service said a token or sealed keys")
		}
	}
}
