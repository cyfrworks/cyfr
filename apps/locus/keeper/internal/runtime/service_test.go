// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package runtime

import (
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/protocol"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// The service's starts, kills and reports at its listener, its runners
// shell runners whose control lines the test hands their handles.

// fresh is the pool's fresh runner, once one is attached.
func (r *serviceRig) fresh() *Handle {
	r.t.Helper()
	var h *Handle
	r.waitUntil("a fresh runner", func() bool {
		for _, p := range r.svc.pool.Runners() {
			if p.State == "fresh" {
				h = p.Handle
				return true
			}
		}
		return false
	})
	return h
}

// running starts a, and answers the runner it was given.
func (r *serviceRig) running(a runtimetest.Attempt) *Handle {
	r.t.Helper()
	r.started(a)
	return r.runnerOf(a.Assignment.ExecutionID)
}

// A start addressed to another worker service, or another boot of this
// one, is malformed and starts nothing: the host sees no request.
func TestAStartForAnotherServiceOrBootIsMalformedAndReachesNothing(t *testing.T) {
	r := startService(t)
	echo := component(t, "echo.wasm")
	for _, a := range []runtimetest.Attempt{
		r.attempt(echo, func(o *runtimetest.AttemptOptions) { o.Service = "wrk_other" }),
		r.attempt(echo, func(o *runtimetest.AttemptOptions) { o.Boot = "boot_other" }),
	} {
		if status, answer := r.start(a); status != 200 || answer != malformedAnswer {
			t.Fatalf("the start was answered %d %s", status, answer)
		}
	}
	if got := r.attempts(); len(got) != 0 {
		t.Fatalf("the service holds %v", got)
	}
	if seen := r.host.Requests(""); len(seen) != 0 {
		t.Fatalf("the host saw %v", seen)
	}
}

// A start whose input is not the one its digest names, whose keys do not
// open as its attempt on this service, or whose execution the service
// already runs, is malformed.
func TestAStartWhoseInputOrKeysAreNotItsOwnOrWhoseExecutionRunsIsMalformed(t *testing.T) {
	r := startService(t)
	echo := component(t, "echo.wasm")
	a := r.attempt(echo)
	other := r.attempt(echo)
	stranger := runtimetest.NewServiceKey(t, testService)
	for why, args := range map[string]map[string]any{
		"another input":           with(r.startArgs(a), "input", `{"function":"compute","args":{"input":"other"}}`),
		"another attempt's keys":  with(r.startArgs(a), "sealed_keys", runtimetest.SealedKeys(t, r.key, other)),
		"keys of another service": with(r.startArgs(a), "sealed_keys", runtimetest.SealedKeys(t, stranger, a)),
		"keys not sealed":         with(r.startArgs(a), "sealed_keys", "not sealed"),
	} {
		if status, answer := r.call("start", args); status != 200 || answer != malformedAnswer {
			t.Errorf("%s: the start was answered %d %s", why, status, answer)
		}
	}
	if got := r.attempts(); len(got) != 0 {
		t.Fatalf("the service holds %v", got)
	}
	r.started(a)
	if status, answer := r.start(a); status != 200 || answer != malformedAnswer {
		t.Fatalf("the second start of a running execution was answered %d %s", status, answer)
	}
	equal(t, "what the service holds", r.attempts(), []string{a.Assignment.Attempt})
}

func with(args map[string]any, name string, value any) map[string]any {
	out := map[string]any{}
	for k, v := range args {
		out[k] = v
	}
	out[name] = value
	return out
}

// A start none of which reached its runner, its write refused unwritten in
// each way a write is, is sent once to another runner, which holds it; the
// first runner never had it.
func TestAStartWhoseWriteReachedNothingIsSentToAnother(t *testing.T) {
	for _, refusal := range []error{keeperclient.ErrControlClosed, keeperclient.ErrBusy, keeperclient.ErrSpawnDone, keeperclient.ErrChannelLost} {
		t.Run(refusal.Error(), func(t *testing.T) {
			r := startService(t)
			first := r.fresh()
			r.keeper.set(func(k *poolKeeper) { k.refuseWrite, k.refuseWrites = refusal, 1 })
			a := r.attempt(component(t, "echo.wasm"))
			r.started(a)
			holder := r.runnerOf(a.Assignment.ExecutionID)
			if holder == first {
				t.Fatal("the start stayed with the runner it reached nothing of")
			}
			r.waitUntil("the work written", func() bool { return len(r.given(a)) == 1 })
			equal(t, "the runners given the work", r.given(a), []string{holder.ID()})
			equal(t, "what the service holds", r.attempts(), []string{a.Assignment.Attempt})
		})
	}
}

// A start whose write may have arrived is never sent again: it answers
// unavailable, and no other runner is given it.
func TestAStartWhoseWriteMayHaveArrivedIsNotSentAgain(t *testing.T) {
	r := startService(t)
	r.fresh()
	r.keeper.set(func(k *poolKeeper) { k.refuseWrite, k.refuseWrites = errors.New("the connection broke mid-write"), 1 })
	a := r.attempt(component(t, "echo.wasm"))
	if status, answer := r.start(a); status != 503 || answer != unavailableAnswer {
		t.Fatalf("the start was answered %d %s", status, answer)
	}
	if spawns := len(r.keeper.spawned()); spawns > 2 {
		t.Fatalf("%d runners were spawned", spawns)
	}
	if got := r.attempts(); len(got) != 0 {
		t.Fatalf("the service holds %v", got)
	}
}

// A start whose runner's handle died holding it is never sent again: it
// answers unavailable, and the service lives: the next start is served.
func TestAStartWhoseHandleDiedHoldingItIsNotSentAgainAndTheServiceLives(t *testing.T) {
	r := startService(t)
	r.fresh()
	r.keeper.set(func(k *poolKeeper) { k.panicRun = true })
	a := r.attempt(component(t, "echo.wasm"))
	if status, answer := r.start(a); status != 503 || answer != unavailableAnswer {
		t.Fatalf("the start was answered %d %s", status, answer)
	}
	if len(r.given(a)) != 0 {
		t.Fatalf("the work was given to %v", r.given(a))
	}
	if asked := r.runAsks(); len(asked) != 1 {
		t.Fatalf("the runners asked to run it: %v", asked)
	}
	r.keeper.set(func(k *poolKeeper) { k.panicRun = false })
	r.started(r.attempt(component(t, "echo.wasm")))
}

// runAsks are the runners the keeper was asked to make run, in order.
func (r *serviceRig) runAsks() []string {
	r.keeper.mu.Lock()
	defer r.keeper.mu.Unlock()
	var out []string
	for _, req := range r.keeper.asked {
		if req.Type == protocol.TypeAssign && req.Kind == protocol.KindRun && !slices.Contains(out, req.Place) {
			out = append(out, req.Place)
		}
	}
	return out
}

// A start whose keeper leaves its runner's assign unanswered goes to
// another; one whose second assign is left too is unavailable, its work
// written to neither runner, both released; the next start is served by a
// third runner.
func TestAStartWhoseKeeperLeavesBothAssignsUnansweredIsUnavailable(t *testing.T) {
	r := startService(t)
	r.fresh()
	r.keeper.set(func(k *poolKeeper) { k.holdRuns = true })
	a := r.attempt(component(t, "echo.wasm"))
	if status, answer := r.start(a); status != 503 || answer != unavailableAnswer {
		t.Fatalf("the start was answered %d %s", status, answer)
	}
	if len(r.given(a)) != 0 {
		t.Fatalf("the work was written to %v", r.given(a))
	}
	asked := []string{}
	r.keeper.mu.Lock()
	requests := append([]protocol.Request(nil), r.keeper.asked...)
	r.keeper.mu.Unlock()
	for _, req := range requests {
		if req.Type == protocol.TypeAssign && req.Kind == protocol.KindRun && !slices.Contains(asked, req.Place) {
			asked = append(asked, req.Place)
		}
	}
	if len(asked) != 2 {
		t.Fatalf("the runners asked to run it: %v", asked)
	}
	r.waitUntil("both runners released", func() bool {
		released := strings.Join(r.keeper.released(), " ")
		return strings.Contains(released, asked[0]) && strings.Contains(released, asked[1])
	})
	r.keeper.set(func(k *poolKeeper) { k.holdRuns = false })
	next := r.attempt(component(t, "echo.wasm"))
	holder := r.running(next)
	if slices.Contains(asked, holder.ID()) {
		t.Fatal("the next start went to a runner of the first")
	}
}

// A start whose every write reaches nothing is sent once more and no
// further: an idle runner of its athanor and the fresh one, both attached,
// each refuse it unwritten, and it is unavailable, given to none.
func TestAStartIsSentOnceMoreAndNoFurther(t *testing.T) {
	r := startService(t)
	echo := component(t, "echo.wasm")
	first := r.attempt(echo)
	h := r.running(first)
	r.frame(h, runnerwire.Complete{ExecutionID: first.Assignment.ExecutionID, Clean: true})
	r.waitUntil("the runner idle", func() bool { return r.stateOf(h) == "idle" })
	r.fresh()
	r.keeper.set(func(k *poolKeeper) { k.refuseWrite, k.refuseWrites = keeperclient.ErrControlClosed, 1000 })
	a := r.attempt(echo)
	if status, answer := r.start(a); status != 503 || answer != unavailableAnswer {
		t.Fatalf("the start was answered %d %s", status, answer)
	}
	if got := r.attempts(); len(got) != 0 || len(r.given(a)) != 0 {
		t.Fatalf("the service holds %v; given %v", got, r.given(a))
	}
	r.keeper.mu.Lock()
	refused := 1000 - r.keeper.refuseWrites
	r.keeper.mu.Unlock()
	if refused != 2 {
		t.Fatalf("%d writes were refused; it was sent to %d runners", refused, refused)
	}
}

// waitingForRoom has a first start take the fresh runner and a second
// start's runner wait for its place, which the keeper holds; it answers the
// second start's answer when it comes, and its runner's place.
func (r *serviceRig) waitingForRoom(second runtimetest.Attempt) (answered chan [2]string, place string) {
	r.t.Helper()
	r.fresh()
	r.keeper.set(func(k *poolKeeper) { k.holdPlaces = true })
	r.started(r.attempt(component(r.t, "echo.wasm")))
	answered = make(chan [2]string, 1)
	go func() {
		status, answer := r.start(second)
		answered <- [2]string{itoa(status), answer}
	}()
	h := r.runnerOf(second.Assignment.ExecutionID)
	r.waitUntil("the second start's place held", func() bool { return slices.Contains(r.keeper.heldPlaces(), h.ID()) })
	return answered, h.ID()
}

func itoa(n int) string { return strconv.Itoa(n) }

// A start waiting for its runner's room is served once the keeper places it
// past 5 s, and the service answers its status and kills meanwhile.
func TestAStartWaitingForRoomIsServedOnceItsRunnerIsPlacedAndTheServiceAnswersMeanwhile(t *testing.T) {
	r := startService(t)
	second := r.attempt(component(t, "echo.wasm"))
	answered, place := r.waitingForRoom(second)
	if got := r.attempts(); len(got) != 1 {
		t.Fatalf("while a start waits the service holds %v", got)
	}
	if status, answer := r.kill("exec_nobody_holds"); status != 200 || answer != notFoundAnswer {
		t.Fatalf("a kill meanwhile was answered %d %s", status, answer)
	}
	select {
	case a := <-answered:
		t.Fatalf("the waiting start was answered %v", a)
	case <-time.After(5 * time.Second): // sleep-ok: the plan's "past 5 s": nothing answers a start waiting for room
	}
	r.keeper.answerPlace(place, nil)
	if a := <-answered; a != [2]string{"200", okAnswer} {
		t.Fatalf("the start was answered %v", a)
	}
	r.waitUntil("the work written", func() bool { return len(r.given(second)) == 1 })
	equal(t, "the runners given it", r.given(second), []string{place})
}

// A start whose runner the keeper finds no room for is refused no_memory
// with what holds the memory as the keeper said it, never at 5 s; the
// status names no refusal, and the next start is served once there is
// room.
func TestAStartTheKeeperFindsNoRoomForIsRefusedNoMemoryWithWhatHoldsIt(t *testing.T) {
	r := startService(t)
	second := r.attempt(component(t, "echo.wasm"))
	answered, place := r.waitingForRoom(second)
	select {
	case a := <-answered:
		t.Fatalf("the waiting start was answered %v", a)
	case <-time.After(5 * time.Second): // sleep-ok: the plan's "never at 5 s"
	}
	held := &protocol.Held{Need: 41943040, Free: 0, Mine: []protocol.Holding{}, Others: 2147483648}
	r.keeper.answerPlace(place, &keeperclient.Refusal{Code: protocol.CodeNoMemory, Held: held})
	want := `{"v":3,"error":"no_memory","held":{"free":0,"mine":[],"need":41943040,"others_bytes":2147483648}}`
	if a := <-answered; a != [2]string{"503", want} {
		t.Fatalf("the start was answered %v", a)
	}
	if st := r.status(); st["refusal"] != nil {
		t.Fatalf("the status names the refusal %v", st["refusal"])
	}
	if r.log.has("the keeper refuses runners") {
		t.Fatal("a refusal for room was taken for the keeper refusing runners")
	}
	if len(r.given(second)) != 0 {
		t.Fatal("the refused start's work was given")
	}
	r.placeAll()
	r.started(r.attempt(component(t, "echo.wasm")))
}

// placeAll ends the holding of places, answering each place held.
func (r *serviceRig) placeAll() {
	r.keeper.set(func(k *poolKeeper) { k.holdPlaces = false })
	for _, id := range r.keeper.heldPlaces() {
		r.keeper.answerPlace(id, nil)
	}
}

// A kill of a start whose runner waits for the keeper's room gives that
// place up at once and is ok; the start answers unavailable with no
// sentence, its work given to no runner.
func TestAKillOfAStartWaitingForRoomGivesItsPlaceUpAndItIsUnavailable(t *testing.T) {
	r := startService(t)
	second := r.attempt(component(t, "echo.wasm"))
	answered, place := r.waitingForRoom(second)
	if status, answer := r.kill(second.Assignment.ExecutionID); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	// At the kill, well inside the place's own wait for room (placeWait).
	r.waitWithin(5*time.Second, "the place given up at the kill", func() bool { return !slices.Contains(r.keeper.heldPlaces(), place) })
	if a := <-answered; a != [2]string{"503", unavailableAnswer} {
		t.Fatalf("the killed start was answered %v", a)
	}
	if len(r.given(second)) != 0 || slices.Contains(r.attempts(), second.Assignment.Attempt) {
		t.Fatal("the killed start's work was given")
	}
}

// A kill reaches the runner holding a child alone: that runner is sent a
// cancel_child, the other nothing; a kill of what no runner holds is
// not_found, and of what a runner of this boot held, ok again.
func TestAKillReachesTheRunnerHoldingAChildAloneAndFindsNothingNoRunnerHolds(t *testing.T) {
	r := startService(t)
	echo := component(t, "echo.wasm")
	a := r.attempt(echo, func(o *runtimetest.AttemptOptions) { o.AthanorID = "ath_a" })
	b := r.attempt(echo, func(o *runtimetest.AttemptOptions) { o.AthanorID = "ath_b" })
	ha, hb := r.running(a), r.running(b)
	r.frame(ha, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"})
	r.waitUntil("the child held", func() bool { return slices.Contains(r.attempts(), "att_child") })
	if status, answer := r.kill("exec_child"); status != 200 || answer != okAnswer {
		t.Fatalf("the child's kill was answered %d %s", status, answer)
	}
	r.waitUntil("the cancel written", func() bool { return len(r.cancels(ha)) == 1 })
	equal(t, "the cancels of the child's runner", r.cancels(ha), []string{"exec_child"})
	equal(t, "the cancels of the other", r.cancels(hb), []string(nil))
	if status, answer := r.kill("exec_nobody_ran"); status != 200 || answer != notFoundAnswer {
		t.Fatalf("a kill of nothing was answered %d %s", status, answer)
	}
	r.frame(ha, runnerwire.Complete{ExecutionID: a.Assignment.ExecutionID, Clean: false})
	r.waitUntil("the child let go", func() bool { return !slices.Contains(r.attempts(), "att_child") })
	for _, id := range []string{a.Assignment.ExecutionID, "exec_child"} {
		if status, answer := r.kill(id); status != 200 || answer != okAnswer {
			t.Fatalf("a kill of %s, ended, was answered %d %s", id, status, answer)
		}
	}
	if status, answer := r.kill("exec_nobody_ran"); status != 200 || answer != notFoundAnswer {
		t.Fatalf("a kill of nothing was answered %d %s", status, answer)
	}
}

// cancels are the cancel_child lines h's shell runner read, by execution.
func (r *serviceRig) cancels(h *Handle) []string {
	var out []string
	for _, line := range r.readBy(h) {
		m, err := runnerwire.Decode([]byte(line))
		if c, ok := m.(runnerwire.CancelChild); err == nil && ok {
			out = append(out, c.ExecutionID)
		}
	}
	return out
}

// readBy are the lines h's shell runner read, in order.
func (r *serviceRig) readBy(h *Handle) []string {
	var out []string
	for _, line := range r.recorded() {
		if id, rest, ok := strings.Cut(line, " "); ok && id == h.ID() {
			out = append(out, rest)
		}
	}
	return out
}

// A kill of a root taints its runner with the release grace; its end is
// reported once, naming the root; a kill of it again is ok, and of an
// execution never here not_found.
func TestAKillOfARootEndsItsRunnerWithTheGraceItsEndIsReportedOnceAndItIsOkAgain(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	if status, answer := r.kill(a.Assignment.ExecutionID); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	r.waitUntil("the release", func() bool { return slices.Contains(r.keeper.released(), h.ID()+" 2000") })
	r.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{a.Assignment.Attempt}})
	report := r.report()
	equal(t, "the report's attempts", attemptsOf(report), []string{a.Assignment.Attempt})
	equal(t, "the report's runner", report["runner"], h.ID())
	equal(t, "the report's member", report["member"], r.host.Member)
	if status, answer := r.kill(a.Assignment.ExecutionID); status != 200 || answer != okAnswer {
		t.Fatalf("the kill again was answered %d %s", status, answer)
	}
	if status, answer := r.kill("exec_never_here"); status != 200 || answer != notFoundAnswer {
		t.Fatalf("a kill of nothing was answered %d %s", status, answer)
	}
	if got := r.attempts(); len(got) != 0 {
		t.Fatalf("the service still holds %v", got)
	}
}

// A child's cancel, then its runner's unclean completion, is reported once,
// naming the child, under the runner the service assigned.
func TestAChildsCancelThenItsRunnersUncleanCompletionIsReportedNamingIt(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"})
	r.waitUntil("the child held", func() bool { return slices.Contains(r.attempts(), "att_child") })
	if status, answer := r.kill("exec_child"); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	r.waitUntil("the cancel written", func() bool { return len(r.cancels(h)) == 1 })
	r.frame(h, runnerwire.Complete{ExecutionID: a.Assignment.ExecutionID, Clean: false})
	report := r.report()
	equal(t, "the report's attempts", sorted(attemptsOf(report)), sorted([]string{a.Assignment.Attempt, "att_child"}))
	equal(t, "the report's runner", report["runner"], h.ID())
	r.waitUntil("nothing held", func() bool { return len(r.attempts()) == 0 })
}

func sorted(s []string) []string {
	out := append([]string(nil), s...)
	slices.Sort(out)
	return out
}

// A child cancelled only by the offer to every busy runner, its word not yet
// come when the kill was, is reported too.
func TestAChildCancelledOnlyByTheOfferToEveryBusyRunnerIsReported(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	if status, answer := r.kill("exec_child"); status != 200 || answer != notFoundAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	r.waitUntil("the cancel offered", func() bool { return len(r.cancels(h)) == 1 })
	r.frame(h, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"},
		runnerwire.Complete{ExecutionID: a.Assignment.ExecutionID, Clean: false})
	equal(t, "the report's attempts", sorted(attemptsOf(r.report())), sorted([]string{a.Assignment.Attempt, "att_child"}))
}

// A thousand kills of what no runner holds are each not_found and leave a
// runner's cancelled children its own: a child it holds, killed three
// times, is its one cancelled child, and its unclean completion is
// reported naming it.
func TestAThousandKillsOfWhatNoRunnerHoldsLeaveARunnersCancelledChildrenItsOwn(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"})
	r.waitUntil("the child held", func() bool { return slices.Contains(r.attempts(), "att_child") })
	for i := 0; i < 1000; i++ {
		if status, answer := r.kill("exec_nobody_ran_" + itoa(i)); status != 200 || answer != notFoundAnswer {
			t.Fatalf("kill %d was answered %d %s", i, status, answer)
		}
	}
	for i := 0; i < 3; i++ {
		if status, answer := r.kill("exec_child"); status != 200 || answer != okAnswer {
			t.Fatalf("the child's kill was answered %d %s", status, answer)
		}
	}
	r.frame(h, runnerwire.Complete{ExecutionID: a.Assignment.ExecutionID, Clean: false})
	equal(t, "the report's attempts", sorted(attemptsOf(r.report())), sorted([]string{a.Assignment.Attempt, "att_child"}))
}

// A runner's complete is its subtree's end whatever execution it names:
// the pool tells one end of a subtree, so one naming another execution ends
// what the service holds for it, reported as any unclean completion after a
// cancel is.
func TestACompleteNamingAnotherExecutionEndsTheRunnersSubtree(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"})
	r.waitUntil("the child held", func() bool { return slices.Contains(r.attempts(), "att_child") })
	if status, answer := r.kill("exec_child"); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	r.frame(h, runnerwire.Complete{ExecutionID: "exec_someone_else", Clean: false})
	equal(t, "the report's attempts", sorted(attemptsOf(r.report())), sorted([]string{a.Assignment.Attempt, "att_child"}))
	r.waitUntil("nothing held", func() bool { return len(r.attempts()) == 0 })
}

// A kill offered before a runner was assigned is never that runner's
// cancelled child: its unclean completion is not reported.
func TestAKillOfferedBeforeARunnerWasAssignedIsNeverItsCancelledChild(t *testing.T) {
	r := startService(t)
	echo := component(t, "echo.wasm")
	r.running(r.attempt(echo, func(o *runtimetest.AttemptOptions) { o.AthanorID = "ath_first" }))
	if status, answer := r.kill("exec_x"); status != 200 || answer != notFoundAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	later := r.attempt(echo, func(o *runtimetest.AttemptOptions) { o.AthanorID = "ath_later" })
	h := r.running(later)
	r.frame(h, runnerwire.Child{ExecutionID: "exec_x", Attempt: "att_x"})
	r.waitUntil("the child held", func() bool { return slices.Contains(r.attempts(), "att_x") })
	r.frame(h, runnerwire.Complete{ExecutionID: later.Assignment.ExecutionID, Clean: false})
	r.waitUntil("the later subtree ended", func() bool { return !slices.Contains(r.attempts(), "att_x") })
	r.awaitReports()
	if got := r.reports(); len(got) != 0 {
		t.Fatalf("the host saw %v", got)
	}
}

// An unclean completion with no child cancelled is not reported.
func TestAnUncleanCompletionWithNoChildCancelledIsNotReported(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"},
		runnerwire.Complete{ExecutionID: a.Assignment.ExecutionID, Clean: false})
	r.waitUntil("nothing held", func() bool { return len(r.attempts()) == 0 })
	r.awaitReports()
	if got := r.reports(); len(got) != 0 {
		t.Fatalf("the host saw %v", got)
	}
}

// A runner that ends without an exit is reported holding its root and its
// children, with no refusal and no memory limit; one the kernel ended for
// memory with the limit that ended it.
func TestARunnerThatEndsWithoutAnExitIsReportedHoldingWhatItHeld(t *testing.T) {
	code := 137
	signal := "SIGSYS"
	for _, c := range []struct {
		why    string
		exit   protocol.Exited
		memory any
	}{
		{"code 137", protocol.NewExited("", &code, nil, nil), nil},
		{"SIGSYS", protocol.NewExited("", nil, &signal, nil), nil},
		{"the cap", protocol.NewExited("", &code, nil, ptr(protocol.MemoryCap)), "cap"},
		{"the machine", protocol.NewExited("", &code, nil, ptr(protocol.MemoryMachine)), "machine"},
		{"either", protocol.NewExited("", &code, nil, ptr(protocol.MemoryEither)), "either"},
	} {
		t.Run(c.why, func(t *testing.T) {
			r := startService(t)
			a := r.attempt(component(t, "echo.wasm"))
			h := r.running(a)
			r.frame(h, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"})
			r.waitUntil("the child held", func() bool { return slices.Contains(r.attempts(), "att_child") })
			r.spawnOf(h).inject(keeperclient.Event{Kind: keeperclient.EventExited, Exit: c.exit})
			report := r.report()
			equal(t, "the report's attempts", sorted(attemptsOf(report)), sorted([]string{a.Assignment.Attempt, "att_child"}))
			if _, has := report["refusal"]; has {
				t.Fatalf("the report carries a refusal: %v", report)
			}
			equal(t, "the report's memory", report["memory"], c.memory)
		})
	}
}

func ptr(s string) *string { return &s }

// A runner the keeper refused after its start was answered is reported
// with its refusal's code where CYFR has words for it, and none otherwise.
func TestARunnerTheKeeperRefusedAfterItsStartIsReportedWithItsRefusalsCode(t *testing.T) {
	for code, want := range map[string]any{"capacity": "capacity", "uid_busy": nil} {
		t.Run(code, func(t *testing.T) {
			r := startService(t)
			a := r.attempt(component(t, "echo.wasm"))
			h := r.running(a)
			r.spawnOf(h).inject(keeperclient.Event{Kind: keeperclient.EventRefused, Code: code})
			report := r.report()
			equal(t, "the report's attempts", attemptsOf(report), []string{a.Assignment.Attempt})
			equal(t, "the report's refusal", report["refusal"], want)
		})
	}
}

// A start that finds every uid held by runners at work is never answered ok
// for a runner the keeper has no uid for: the keeper is asked no spawn past
// its uids, and the start is refused for capacity at once (P7's finding 1:
// twelve athanors at once on eight uids). A spawn more is refused only once
// the test opens its gate, after its run assign was answered: the keeper's
// order in which such a start was answered ok and its run then reported.
func TestAStartFindingEveryUidHeldByRunnersAtWorkIsNeverAcceptedForARunnerWithNoUid(t *testing.T) {
	r := startService(t, func(o *ServiceOptions) {
		o.Keeper.(*poolKeeper).set(func(k *poolKeeper) { k.uids = 2 })
	})
	echo := component(t, "echo.wasm")
	r.running(r.attempt(echo))
	r.running(r.attempt(echo))
	gate := make(chan struct{})
	r.keeper.set(func(k *poolKeeper) { k.refuseSpawn = &spawnRefusal{code: protocol.CodeCapacity, gate: gate} })
	status, answer := r.start(r.attempt(echo))
	close(gate)
	spawns := len(r.keeper.spawned())
	if spawns > 2 {
		r.waitUntil("its report", func() bool { return len(r.reports()) > 0 })
	}
	r.awaitReports()
	capacity := `{"v":3,"error":"unavailable","message":"cyfr-locus refused to start a runner (capacity)"}`
	if status != 503 || answer != capacity || spawns != 2 || len(r.reports()) > 0 {
		t.Fatalf("the start was answered %d %s, the keeper was asked %d spawns on 2 uids, and the host saw %v",
			status, answer, spawns, r.reports())
	}
}

// An exit is reported under the runner the service assigned, never the one
// it names; with what the service held first, a cancelled child it leaves
// out among them, then what it lists that the service does not hold; one
// naming nothing open, as a runner refusing its reuse sends, still names
// the root, and the runner is never handed out again.
func TestAnExitIsReportedUnderTheAssignedRunnerNamingWhatTheServiceHeld(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Child{ExecutionID: "exec_child", Attempt: "att_child"},
		runnerwire.Child{ExecutionID: "exec_other", Attempt: "att_other"})
	r.waitUntil("the children held", func() bool { return len(r.attempts()) == 3 })
	if status, answer := r.kill("exec_child"); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	r.frame(h, runnerwire.Exit{Runner: "runner_named_in_the_frame", Open: []string{a.Assignment.Attempt, "att_unheld"}})
	report := r.report()
	equal(t, "the report's runner", report["runner"], h.ID())
	equal(t, "the report's attempts", attemptsOf(report), []string{a.Assignment.Attempt, "att_child", "att_other", "att_unheld"})

	r2 := startService(t)
	b := r2.attempt(component(t, "echo.wasm"))
	hb := r2.running(b)
	r2.frame(hb, runnerwire.Exit{Runner: hb.ID(), Open: []string{}})
	equal(t, "the report's attempts", attemptsOf(r2.report()), []string{b.Assignment.Attempt})
	r2.waitUntil("the runner never offered again", func() bool { s := r2.stateOf(hb); return s == "" || s == "tainted" })
}

// A runner starting a child past what one report can name is ended once, as
// a kill of its root ends it; the children past the bound are ended for the
// service (their kills ok), and its report names what the service held,
// the root first, within the body's bound.
func TestARunnerStartingAChildPastTheBoundIsEndedAndItsReportNamesWhatWasHeld(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	max := workerwire.MaxReportAttempts
	var held []string
	var frames []runnerwire.Message
	for i := 1; i < max; i++ {
		id := longID("att", i)
		held = append(held, id)
		frames = append(frames, runnerwire.Child{ExecutionID: longID("exec", i), Attempt: id})
	}
	r.frame(h, frames...)
	r.waitUntil("every child held", func() bool { return len(r.attempts()) == max })
	if got := r.keeper.released(); len(got) != 0 {
		t.Fatalf("released before the bound: %v", got)
	}
	r.frame(h, runnerwire.Child{ExecutionID: "exec_past_1", Attempt: "att_past_1"},
		runnerwire.Child{ExecutionID: "exec_past_2", Attempt: "att_past_2"})
	r.waitUntil("the runner ended", func() bool { return len(r.keeper.released()) == 1 })
	equal(t, "the releases", r.keeper.released(), []string{h.ID() + " 2000"})
	for _, id := range []string{"exec_past_1", "exec_past_2"} {
		if status, answer := r.kill(id); status != 200 || answer != okAnswer {
			t.Fatalf("a kill of %s was answered %d %s", id, status, answer)
		}
	}
	r.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{"att_past_1"}})
	report := r.report()
	got := attemptsOf(report)
	if len(got) != max || got[0] != a.Assignment.Attempt || slices.Contains(got, "att_past_1") || slices.Contains(got, "att_past_2") {
		t.Fatalf("the report names %d attempts, first %s", len(got), got[0])
	}
	equal(t, "the children it names", sorted(got[1:]), sorted(held))
	body := r.host.Requests("runner_exited")[0].Body
	if len(body) > workerwire.MaxBodyBytes {
		t.Fatalf("the report's body is %d bytes", len(body))
	}
	if r.log.count("started a child past the 2033 attempts one report can name, and is ended") != 1 {
		t.Fatalf("the log: %v", r.log.all())
	}
}

// longID is a long id of a kind, numbered i.
func longID(kind string, i int) string { return fmt.Sprintf("%s_%0*d", kind, 200, i) }

// An end report at its bound, every child it names at the longest id the
// protocol carries and every byte of each one JSON writes as two, and the
// memory limit that ended the runner the longest one, fits the host API's
// bound and is accepted: the host verifies and answers it, refuses
// nothing, and it names the root first and every child the service held.
func TestAnEndReportAtItsBoundWithEveryAttemptAtItsLongestFitsAndIsAccepted(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	max := workerwire.MaxReportAttempts
	held := worstIDs(max - 1)
	var frames []runnerwire.Message
	for i, id := range held {
		frames = append(frames, runnerwire.Child{ExecutionID: "exec_child_" + itoa(i+1), Attempt: id})
	}
	r.frame(h, frames...)
	r.waitUntil("every child held", func() bool { got, _ := r.svc.Attempts(); return len(got) == max })
	code := 137
	r.spawnOf(h).inject(keeperclient.Event{Kind: keeperclient.EventExited, Exit: protocol.NewExited("", &code, nil, ptr(protocol.MemoryMachine))})
	report := r.report()
	got := attemptsOf(report)
	if len(got) != max || report["memory"] != "machine" {
		t.Fatalf("the report names %d attempts of %d, the memory %v", len(got), max, report["memory"])
	}
	if got[0] != a.Assignment.Attempt {
		t.Fatalf("the report names %q first, not the root", got[0])
	}
	equal(t, "the children it names", sorted(got[1:]), sorted(held))
	if body := r.host.Requests("runner_exited")[0].Body; len(body) > workerwire.MaxBodyBytes {
		t.Fatalf("the report's body is %d bytes", len(body))
	}
	for _, req := range r.host.Requests("") {
		if req.Refused != "" {
			t.Fatalf("the host refused a %s: %s", req.Op, req.Refused)
		}
	}
	if r.log.has("was not reported") || r.log.has("out of its report") {
		t.Fatalf("the log: %v", r.log.all())
	}
}

// worstIDs are n distinct ids, each the longest the protocol carries and
// every byte of it one JSON writes as two: a report at its largest.
func worstIDs(n int) []string {
	escaped := strings.NewReplacer("0", `"`, "1", `\`)
	out := make([]string, n)
	for i := range out {
		bits := escaped.Replace(fmt.Sprintf("%012b", i+1))
		out[i] = strings.Repeat(`\`, macenvelope.MaxText-len(bits)) + bits
	}
	return out
}

// An exit listing ids the service does not hold follows the held ones, in
// its order and each once, up to the bound; the rest is left out and
// counted in the log.
func TestAnExitsUnheldIdsFollowTheHeldOnesUpToTheBound(t *testing.T) {
	r := startService(t)
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	var frames []runnerwire.Message
	var held []string
	for i := 1; i <= 1500; i++ {
		id := "att_held_" + itoa(i%1000) + "_" + itoa(i/1000)
		held = append(held, id)
		frames = append(frames, runnerwire.Child{ExecutionID: "exec_held_" + itoa(i%1000) + "_" + itoa(i/1000), Attempt: id})
	}
	r.frame(h, frames...)
	r.waitUntil("every child held", func() bool { return len(r.attempts()) == 1501 })
	open := []string{a.Assignment.Attempt, held[0]}
	var unheld []string
	for i := 0; i < 1022; i++ {
		id := "att_unheld_" + itoa(i%1000) + "_" + itoa(i/1000)
		unheld = append(unheld, id)
		open = append(open, id)
	}
	r.frame(h, runnerwire.Exit{Runner: h.ID(), Open: open})
	got := attemptsOf(r.report())
	max := workerwire.MaxReportAttempts
	if len(got) != max || got[0] != a.Assignment.Attempt {
		t.Fatalf("the report names %d attempts", len(got))
	}
	equal(t, "the held it names", sorted(got[1:1501]), sorted(held))
	equal(t, "the unheld it names", got[1501:], unheld[:max-1501])
	if !r.log.has("leaves " + itoa(1022-(max-1501)) + " attempts out of its report") {
		t.Fatalf("the log: %v", r.log.all())
	}
}

// Awaiting the reports answers at once with none in flight, and with one
// in flight once CYFR answers it.
func TestAwaitingTheReportsAnswersOnceEveryReportInFlightIsAnswered(t *testing.T) {
	r := startService(t)
	r.awaitReports()
	release := make(chan struct{})
	r.host.Script("runner_exited", func(map[string]any, runtimetest.Call) runtimetest.Answer {
		return runtimetest.Hold(release, runtimetest.Ok(true))
	})
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{a.Assignment.Attempt}})
	r.waitUntil("the report posted", func() bool { return len(r.reports()) == 1 })
	done := make(chan struct{})
	go func() { r.awaitReports(); close(done) }()
	select {
	case <-done:
		t.Fatal("the await answered with a report in flight")
	case <-time.After(200 * time.Millisecond): // sleep-ok: nothing answers while the report is held
	}
	close(release)
	<-done
}

// A report in flight ends with its service.
func TestAReportEndsWithItsService(t *testing.T) {
	r := startService(t)
	r.host.Script("runner_exited", func(map[string]any, runtimetest.Call) runtimetest.Answer {
		return runtimetest.Hold(make(chan struct{}), runtimetest.Ok(true))
	})
	a := r.attempt(component(t, "echo.wasm"))
	h := r.running(a)
	r.frame(h, runnerwire.Exit{Runner: h.ID(), Open: []string{a.Assignment.Attempt}})
	r.waitUntil("the report posted", func() bool { return len(r.reports()) == 1 })
	r.cancel()
	// Well inside the report's call window: it ends with the service, not
	// with its window.
	deadline := time.Now().Add(5 * time.Second)
	for !r.log.has("the exit of runner " + h.ID()) {
		if time.Now().After(deadline) {
			t.Fatalf("the report outlived its service: %v", r.log.all())
		}
		time.Sleep(10 * time.Millisecond) // sleep-ok: a bounded poll of the log
	}
}

// A runner the pool hands out again after its clean completion takes the
// new subtree alone: a kill of the old root or its child is ok and never
// ends it, and nothing of the old subtree is reported.
func TestARunnerHandedOutAgainHoldsTheNewSubtreeAlone(t *testing.T) {
	r := startService(t)
	echo := component(t, "echo.wasm")
	first := r.attempt(echo)
	h := r.running(first)
	r.frame(h, runnerwire.Child{ExecutionID: "exec_first_child", Attempt: "att_first_child"},
		runnerwire.Complete{ExecutionID: first.Assignment.ExecutionID, Clean: true})
	r.waitUntil("the runner idle", func() bool { return r.stateOf(h) == "idle" })
	next := r.attempt(echo)
	if again := r.running(next); again != h {
		t.Fatal("the next start of its athanor got another runner")
	}
	equal(t, "what the service holds", r.attempts(), []string{next.Assignment.Attempt})
	for _, id := range []string{first.Assignment.ExecutionID, "exec_first_child"} {
		if status, answer := r.kill(id); status != 200 || answer != okAnswer {
			t.Fatalf("a kill of %s was answered %d %s", id, status, answer)
		}
	}
	if got := r.keeper.released(); len(got) != 0 || r.stateOf(h) != "busy" {
		t.Fatalf("the reused runner is %s, released %v", r.stateOf(h), got)
	}
	r.awaitReports()
	if got := r.reports(); len(got) != 0 {
		t.Fatalf("the host saw %v", got)
	}
	if status, answer := r.kill(next.Assignment.ExecutionID); status != 200 || answer != okAnswer {
		t.Fatalf("the kill was answered %d %s", status, answer)
	}
	r.waitUntil("the release", func() bool { return slices.Contains(r.keeper.released(), h.ID()+" 2000") })
}
