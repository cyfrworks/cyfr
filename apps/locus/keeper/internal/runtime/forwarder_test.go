// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"github.com/cyfr/locus/keeper/internal/count"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// The forwarder of the runners' operator events (D7): its batches, its
// queue and what it says, over a post the test answers, then through the
// host client to CYFR's stand-in.

// posted is one batch the forwarder posted, and its answer.
type posted struct {
	events []runnerwire.Event
	answer chan batchSent
}

// forwarderRig is a forwarder whose posts the test answers.
type forwarderRig struct {
	t     *testing.T
	f     *Forwarder
	log   *testLog
	posts chan posted
}

func startForwarderRig(t *testing.T, wait time.Duration) *forwarderRig {
	t.Helper()
	r := &forwarderRig{t: t, log: &testLog{}, posts: make(chan posted, 16)}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	r.f = startForwarder(ctx, func(ctx context.Context, events []runnerwire.Event) (reported, string) {
		answer := make(chan batchSent, 1)
		r.posts <- posted{events: events, answer: answer}
		select {
		case a := <-answer:
			return a.outcome, a.why
		case <-ctx.Done():
			return reportedNot, "the forwarder ended"
		}
	}, wait, r.log)
	return r
}

// event n is a formula.cancel whose system_time is n.
func event(n int) runnerwire.Event {
	return runnerwire.Event{Name: "formula.cancel", Measurements: map[string]uint64{"system_time": uint64(n)},
		Metadata: map[string]any{"parent_execution_id": "exec_p", "task_id": "task_t"}}
}

func (r *forwarderRig) forward(from, to int) {
	for n := from; n <= to; n++ {
		r.f.Forward(event(n))
	}
}

// next is the next batch posted, within a bound.
func (r *forwarderRig) next() posted {
	r.t.Helper()
	select {
	case p := <-r.posts:
		return p
	case <-time.After(bounded):
		r.t.Fatal("no batch was posted")
	}
	return posted{}
}

// none is that no batch is posted within d.
func (r *forwarderRig) none(d time.Duration) {
	r.t.Helper()
	select {
	case p := <-r.posts:
		r.t.Fatalf("a batch of %d was posted", len(p.events))
	case <-time.After(d): // sleep-ok: nothing is to be posted in this time
	}
}

func (p posted) is(t *testing.T, from, to int) {
	t.Helper()
	got := make([]int, len(p.events))
	for i, e := range p.events {
		got[i] = int(e.Measurements["system_time"])
	}
	var want []int
	for n := from; n <= to; n++ {
		want = append(want, n)
	}
	equal(t, "the batch", got, want)
}

// A full batch goes at once, the next waits for the one in flight; and a
// short batch goes a wait after its first event.
func TestAFullBatchGoesAtOnceAndTheNextWaitsForTheOneInFlight(t *testing.T) {
	r := startForwarderRig(t, 5*time.Second)
	start := time.Now()
	r.forward(1, 129)
	first := r.next()
	if waited := time.Since(start); waited > time.Second {
		t.Fatalf("a full batch went after %v, not at once", waited)
	}
	first.is(t, 1, 64)
	r.none(200 * time.Millisecond)
	first.answer <- batchSent{outcome: reportedOK}
	second := r.next()
	second.is(t, 65, 128)
	second.answer <- batchSent{outcome: reportedOK}
	third := r.next()
	third.is(t, 129, 129)
	third.answer <- batchSent{outcome: reportedOK}
}

// A short batch goes a wait after its first event, never before.
func TestAShortBatchGoesAWaitAfterItsFirstEvent(t *testing.T) {
	r := startForwarderRig(t, 300*time.Millisecond)
	start := time.Now()
	r.forward(1, 3)
	p := r.next()
	if waited := time.Since(start); waited < 250*time.Millisecond {
		t.Fatalf("a short batch went after %v", waited)
	}
	p.is(t, 1, 3)
	p.answer <- batchSent{outcome: reportedOK}
}

// A batch that reached no connection goes again, whole and first; one whose
// answer was lost never again, logged once.
func TestAKeptBatchGoesAgainFirstAndALostOneNever(t *testing.T) {
	r := startForwarderRig(t, 50*time.Millisecond)
	r.forward(1, 2)
	p := r.next()
	p.is(t, 1, 2)
	r.forward(3, 4)
	p.answer <- batchSent{outcome: reportedKept, why: "no connection to CYFR was made"}
	again := r.next()
	again.is(t, 1, 4)
	again.answer <- batchSent{outcome: reportedNot, why: "uncertain: its answer was lost, and it may have arrived"}
	r.none(300 * time.Millisecond)
	if r.log.count("a batch of 4 runner events was not reported") != 1 || !r.log.has("it is not sent again") {
		t.Fatalf("the log: %v", r.log.all())
	}
	r.forward(5, 5)
	alone := r.next()
	alone.is(t, 5, 5)
	alone.answer <- batchSent{outcome: reportedOK}
}

// While CYFR cannot be reached the forwarder holds 1,024 events, the oldest
// dropped first, across every runner's events, and says once how many it
// dropped.
func TestWhileCYFRCannotBeReachedTheForwarderHolds1024TheOldestDroppedFirst(t *testing.T) {
	r := startForwarderRig(t, 50*time.Millisecond)
	r.forward(1, 1)
	p := r.next()
	r.forward(2, 1101)
	time.Sleep(100 * time.Millisecond) // sleep-ok: the forwarder takes the 1,100 queued before the answer
	p.answer <- batchSent{outcome: reportedKept, why: "no connection to CYFR was made"}
	again := r.next()
	again.is(t, 78, 141)
	again.answer <- batchSent{outcome: reportedOK}
	r.next().answer <- batchSent{outcome: reportedOK}
	r.waitLog("77 runner events were dropped while CYFR could not be reached")
	if n := strings.Count(strings.Join(r.log.all(), "\n"), "77 runner events were dropped"); n != 1 {
		t.Fatalf("said %d times", n)
	}
}

func (r *forwarderRig) waitLog(part string) {
	r.t.Helper()
	deadline := time.Now().Add(bounded)
	for !r.log.has(part) {
		if time.Now().After(deadline) {
			r.t.Fatalf("never logged %q: %v", part, r.log.all())
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the log
	}
}

// A member that answers every batch unavailable is said once as a batch is
// first kept and once as the queue drops for room, never a batch; the
// batch sent at last says how many were dropped.
func TestAMemberWithoutTheControlPlaneIsSaidOnceKeptOnceFullAndOnceSent(t *testing.T) {
	r := startForwarderRig(t, 50*time.Millisecond)
	unavailable := batchSent{outcome: reportedKept, why: "the member that answered does not hold the control plane"}
	r.forward(1, 2)
	for i := 0; i < 5; i++ {
		p := r.next()
		p.is(t, 1, 2)
		p.answer <- unavailable
	}
	p := r.next()
	r.forward(3, 1102)
	time.Sleep(100 * time.Millisecond) // sleep-ok: the forwarder takes the 1,100 queued before the answer
	p.answer <- unavailable
	for i := 0; i < 3; i++ {
		p := r.next()
		p.is(t, 79, 142)
		if i < 2 {
			p.answer <- unavailable
		} else {
			p.answer <- batchSent{outcome: reportedOK}
		}
	}
	r.next().answer <- batchSent{outcome: reportedOK}
	r.waitLog("a kept batch of runner events was sent at last; 78 runner events were dropped while CYFR could not be reached")
	log := strings.Join(r.log.all(), "\n")
	for part, want := range map[string]int{
		"a batch of 2 runner events was not emitted (the member that answered does not hold the control plane); it is kept and sent again": 1,
		"the runner events kept for CYFR fill the queue's 1024: the oldest are dropped for room":                                           1,
		"was sent at last": 1,
	} {
		if n := strings.Count(log, part); n != want {
			t.Errorf("%q said %d times: %s", part, n, log)
		}
	}
}

// A kept batch goes again a whole wait after its answer, on one timer.
func TestAKeptBatchGoesAgainAWholeWaitAfterItsAnswer(t *testing.T) {
	r := startForwarderRig(t, 400*time.Millisecond)
	r.forward(1, 1)
	p := r.next()
	r.forward(2, 2)
	r.none(300 * time.Millisecond)
	p.answer <- batchSent{outcome: reportedKept, why: "no connection to CYFR was made"}
	start := time.Now()
	again := r.next()
	if waited := time.Since(start); waited < 350*time.Millisecond {
		t.Fatalf("sent again after %v", waited)
	}
	again.is(t, 1, 2)
	again.answer <- batchSent{outcome: reportedOK}
	r.none(600 * time.Millisecond)
}

// One event from a runner that then idles reaches CYFR within the wait
// (D7: 1 s and its call).
func TestOneEventOfAnIdleRunnerIsPostedWithinTheWait(t *testing.T) {
	r := startForwarderRig(t, flushWait)
	start := time.Now()
	r.forward(1, 1)
	p := r.next()
	if waited := time.Since(start); waited > flushWait+500*time.Millisecond || waited < flushWait-50*time.Millisecond {
		t.Fatalf("posted after %v", waited)
	}
	p.is(t, 1, 1)
	p.answer <- batchSent{outcome: reportedOK}
}

// eventsHost is CYFR's stand-in serving a service's reports, and a
// forwarder posting to it through the host client.
func eventsHost(t *testing.T) (*runtimetest.Host, *Forwarder, *testLog) {
	t.Helper()
	host := runtimetest.Start(t)
	key := runtimetest.NewServiceKey(t, testService)
	host.Serves(key)
	c, err := NewCredentials(testService, key.Hex, host.URL)
	if err != nil {
		t.Fatal(err)
	}
	log := &testLog{}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	h, count := NewHostClient(), count.New(int64(locusroles.Runtime.Memory.Answering))
	f := startForwarder(ctx, func(ctx context.Context, events []runnerwire.Event) (reported, string) {
		return h.reportEvents(ctx, c, testBoot, events, count, log)
	}, 50*time.Millisecond, log)
	return host, f, log
}

func batches(host *runtimetest.Host) [][]int {
	var out [][]int
	for _, req := range host.Requests("report_events") {
		if req.Refused != "" {
			continue
		}
		var batch []int
		for _, e := range req.Args["events"].([]any) {
			n, _ := wirejson.Uint(e.(map[string]any)["measurements"].(map[string]any)["system_time"], wirejson.MaxSafeInteger)
			batch = append(batch, int(n))
		}
		out = append(out, batch)
	}
	return out
}

// A batch a member that does not hold the control plane refuses 503
// unavailable is sent again, whole and first, logged once as it is kept and
// once as it is sent; none of it is logged by the client.
func TestABatchRefusedUnavailableGoesAgainWholeAndFirst(t *testing.T) {
	host, f, log := eventsHost(t)
	release := make(chan struct{})
	var mu sync.Mutex
	calls := 0
	host.Script("report_events", func(map[string]any, runtimetest.Call) runtimetest.Answer {
		mu.Lock()
		defer mu.Unlock()
		calls++
		if calls == 1 {
			return runtimetest.Hold(release, runtimetest.Status(503, []byte(`{"v":4,"error":"unavailable"}`)))
		}
		return runtimetest.Ok(true)
	})
	f.Forward(event(1))
	f.Forward(event(2))
	waitFor(t, func() bool { return len(host.Requests("report_events")) == 1 })
	f.Forward(event(3))
	close(release)
	waitFor(t, func() bool { return len(batches(host)) == 2 })
	f.Forward(event(4))
	waitFor(t, func() bool { return len(batches(host)) == 3 })
	equal(t, "the batches", batches(host), [][]int{{1, 2}, {1, 2, 3}, {4}})
	all := strings.Join(log.all(), "\n")
	if strings.Count(all, "was not emitted (the member that answered does not hold the control plane); it is kept and sent again until CYFR takes one") != 1 ||
		strings.Count(all, "a kept batch of runner events was sent at last") != 1 || strings.Contains(all, "dropped") {
		t.Fatalf("the log: %s", all)
	}
}

// A batch the listener refuses is not sent again, and is logged once.
func TestABatchTheListenerRefusesIsNotSentAgain(t *testing.T) {
	host, f, log := eventsHost(t)
	host.Answer("report_events", runtimetest.Status(400, []byte(`{"v":4,"error":"malformed"}`)))
	f.Forward(event(1))
	f.Forward(event(2))
	waitFor(t, func() bool { return len(host.Requests("report_events")) == 1 })
	time.Sleep(300 * time.Millisecond) // sleep-ok: nothing more is to be posted
	if n := len(host.Requests("report_events")); n != 1 {
		t.Fatalf("posted %d times", n)
	}
	waitFor(t, func() bool { return log.has("a batch of 2 runner events was not reported") })
	if n := log.count("was not reported"); n != 1 {
		t.Fatalf("the refused batch was logged %d times: %v", n, log.all())
	}
}

// A batch CYFR answers 200 with a refusal naming anything but unavailable
// is done: never sent again, and logged once.
func TestABatchCYFRRefusesOtherwiseThanUnavailableIsNotSentAgain(t *testing.T) {
	host, f, log := eventsHost(t)
	host.Answer("report_events", runtimetest.Refuse("malformed", nil))
	f.Forward(event(1))
	waitFor(t, func() bool { return len(host.Requests("report_events")) == 1 })
	waitFor(t, func() bool { return log.has("a batch of 1 runner events was not reported (malformed)") })
	time.Sleep(300 * time.Millisecond) // sleep-ok: nothing more is to be posted
	if n := len(host.Requests("report_events")); n != 1 {
		t.Fatalf("posted %d times", n)
	}
	if n := log.count("was not reported"); n != 1 {
		t.Fatalf("the refused batch was logged %d times: %v", n, log.all())
	}
}
