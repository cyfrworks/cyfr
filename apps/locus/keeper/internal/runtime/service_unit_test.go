// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"fmt"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/workerapi"
)

// A start's deadline is its assignment's claim_by, on the monotonic clock,
// never further off than the claim window and never past: one past is now.
func TestAStartsDeadlineIsItsClaimByWithinTheClaimWindow(t *testing.T) {
	now := time.Now()
	ms := uint64(now.UnixMilli())
	for why, c := range map[string]struct {
		claimBy uint64
		want    time.Duration
	}{
		"within the window":  {ms + 10_000, 10 * time.Second},
		"past the window":    {ms + 60_000, claimWindow},
		"already past":       {ms - 1_000, 0},
		"none":               {0, 0},
		"as far as a uint64": {1<<64 - 1, claimWindow},
	} {
		if got := deadline(assignment.Assignment{ClaimBy: c.claimBy}, now).Sub(now); got != c.want {
			t.Errorf("%s: %v; want %v", why, got, c.want)
		}
	}
	// It lasts past the longest a runner's place waits for the keeper's
	// room, so a start whose runner waits is answered by its place.
	if claimWindow <= placeWait {
		t.Fatalf("the claim window %v is no longer than a place's wait %v", claimWindow, placeWait)
	}
}

// The service remembers the last ten thousand ids, the oldest dropped
// first; one remembered again keeps its place.
func TestTheServiceRemembersTheLastTenThousandIdsTheOldestDroppedFirst(t *testing.T) {
	m := newMemory(remembered)
	if remembered != 10_000 {
		t.Fatalf("the service remembers %d", remembered)
	}
	for i := 0; i <= remembered; i++ {
		m.remember(fmt.Sprintf("exec_%d", i))
	}
	if m.has("exec_0") || !m.has("exec_1") || !m.has(fmt.Sprintf("exec_%d", remembered)) || len(m.ids) != remembered {
		t.Fatalf("held %d; exec_0 %v", len(m.ids), m.has("exec_0"))
	}
	m.remember("exec_1")
	m.remember("exec_new")
	if m.has("exec_1") || !m.has("exec_2") || len(m.ids) != remembered || len(m.order) != remembered {
		t.Fatalf("an id remembered again lost its place: held %d in an order of %d, exec_2 %v", len(m.ids), len(m.order), m.has("exec_2"))
	}
}

// A start a kill reached while its take was answered, the answer naming a
// runner, never runs: that runner is tainted under the start's execution
// with no grace, and the start answers unavailable. Run on the service's
// state alone, its pool a mailbox the test reads.
func TestAKilledStartWhoseTakeIsAnsweredWithARunnerTaintsItAndIsUnavailable(t *testing.T) {
	pool := &Pool{box: newMailbox[poolMsg](), done: make(chan struct{})}
	o := unreached(t, runtimetest.Start(t))
	st := &serviceState{
		s:    &Service{o: ServiceOptions{ReleaseGraceMs: 2000, Log: &testLog{}}, pool: pool, box: newMailbox[serviceMsg](), ctx: t.Context(), shared: NewShared()},
		held: map[*Handle]*holding{}, roots: map[named]*Handle{}, starting: map[named]*start{},
		takes: map[int]*start{}, assigning: map[*Handle]*assigning{}, refusing: map[*Handle]*start{}, killed: map[named]bool{},
		ended: map[string]*memory{},
	}
	s := &start{work: Work{Assignment: assignment.Assignment{ExecutionID: "exec_k", AthanorID: "ath_k"}, Deadline: time.Now().Add(time.Minute), Opening: o},
		reply: make(chan startAnswer, 1), resend: true, given: make(chan bool, 4), done: make(chan struct{})}
	o.starts <- struct{}{}
	st.onStart(s)
	if !st.onKill(o, "exec_k") {
		t.Fatal("a kill of a start under way was not ok")
	}
	runner := &Handle{id: "runner_k", cmds: newMailbox[handleCmd](), done: make(chan struct{})}
	st.onPool(PoolEvent{Kind: PoolTaken, Label: s.label, Runner: runner})
	select {
	case a := <-s.reply:
		if a.outcome != startUnavailable || a.refusal != nil {
			t.Fatalf("the killed start was answered %+v", a)
		}
	default:
		t.Fatal("the killed start was not answered")
	}
	var taints []taintCmd
	for _, m := range pool.box.Take() {
		if m.taint != nil {
			taints = append(taints, *m.taint)
		}
	}
	equal(t, "the taints", taints, []taintCmd{{runner: "runner_k", graceMs: 0, executionID: "exec_k"}})
	if len(st.assigning) != 0 || len(st.starting) != 0 {
		t.Fatal("the killed start was assigned or kept")
	}
}

// A kill read between a refused place's assign answer and the pool's word
// of the refusal answers ok, and the start answers 503 unavailable with no
// held: the kill came first.
func TestAKillBetweenARefusedPlacesAnswerAndThePoolsWordLeavesTheStartUnavailable(t *testing.T) {
	pool := &Pool{box: newMailbox[poolMsg](), done: make(chan struct{})}
	o := unreached(t, runtimetest.Start(t))
	st := &serviceState{
		s:    &Service{o: ServiceOptions{ReleaseGraceMs: 2000, Log: &testLog{}}, pool: pool, box: newMailbox[serviceMsg](), ctx: t.Context(), shared: NewShared()},
		held: map[*Handle]*holding{}, roots: map[named]*Handle{}, starting: map[named]*start{},
		takes: map[int]*start{}, assigning: map[*Handle]*assigning{}, refusing: map[*Handle]*start{}, killed: map[named]bool{},
		ended: map[string]*memory{},
	}
	s := &start{work: Work{Assignment: assignment.Assignment{ExecutionID: "exec_r", AthanorID: "ath_r"}, Deadline: time.Now().Add(time.Minute), Opening: o},
		reply: make(chan startAnswer, 1), resend: true, given: make(chan bool, 4), done: make(chan struct{})}
	o.starts <- struct{}{}
	st.onStart(s)
	runner := &Handle{id: "runner_r", cmds: newMailbox[handleCmd](), done: make(chan struct{})}
	st.onPool(PoolEvent{Kind: PoolTaken, Label: s.label, Runner: runner})
	st.onAssigned(assignDone{runner: runner, err: &Unsent{Reason: refusedPlace + "no_memory"}})
	if !st.onKill(o, "exec_r") {
		t.Fatal("the kill of a start awaiting the pool's word was not ok")
	}
	refusal := workerapi.KeeperRefusal("no_memory", map[string]any{"need": uint64(1), "free": uint64(0), "mine": []any{}, "others_bytes": uint64(0)})
	st.onPool(PoolEvent{Kind: PoolGone, Runner: runner, Gone: Gone{Kind: GoneRefused, Refusal: &refusal}})
	select {
	case a := <-s.reply:
		if a.outcome != startUnavailable || a.refusal != nil {
			t.Fatalf("the start was answered %+v", a)
		}
	default:
		t.Fatal("the start was not answered")
	}
}

// What an opening ordered before it ended, and is read once a later one of its
// home's is here, reaches nothing of the later one's: neither a start under way,
// nor a run and its child, nor what of its ended; and it hears of none.
func TestAnOrderOfAnEarlierOpeningReachesNothingOfALaterOnes(t *testing.T) {
	pool := &Pool{box: newMailbox[poolMsg](), done: make(chan struct{})}
	host := runtimetest.Start(t)
	earlier, later := unreached(t, host), unreached(t, host.Again())
	if earlier.Home != later.Home {
		t.Fatal("the two are of one home")
	}
	st := &serviceState{
		s:    &Service{o: ServiceOptions{ReleaseGraceMs: 2000, Log: &testLog{}}, pool: pool, box: newMailbox[serviceMsg](), ctx: t.Context(), shared: NewShared()},
		held: map[*Handle]*holding{}, roots: map[named]*Handle{}, starting: map[named]*start{},
		takes: map[int]*start{}, assigning: map[*Handle]*assigning{}, refusing: map[*Handle]*start{}, killed: map[named]bool{},
		ended: map[string]*memory{},
	}
	starts := func(execution string) *start {
		s := &start{work: Work{Assignment: assignment.Assignment{ExecutionID: execution, Attempt: execution + ".1", AthanorID: "ath"}, Deadline: time.Now().Add(time.Minute), Opening: later},
			reply: make(chan startAnswer, 1), resend: true, given: make(chan bool, 4), done: make(chan struct{})}
		later.starts <- struct{}{}
		st.onStart(s)
		return s
	}
	runs := starts("exec_runs")
	runner := &Handle{id: "runner", cmds: newMailbox[handleCmd](), done: make(chan struct{})}
	delete(st.starting, runs.what())
	st.hold(runner, runs)
	st.held[runner].children["exec_child"], st.held[runner].order = "exec_child.1", []string{"exec_child"}
	starts("exec_starts")
	st.remember(&holding{opening: later}, "exec_ended")
	pool.box.Take()
	earlier.close()
	for _, execution := range []string{"exec_starts", "exec_runs", "exec_child", "exec_ended", "exec_none"} {
		for _, o := range []*Opening{earlier, later} {
			if found := st.onKill(o, execution); found != (o == later && execution != "exec_none") {
				t.Errorf("a kill of %s by opening %d: %v", execution, o.Of.Generation, found)
			}
			orders := pool.box.Take()
			if o == earlier && (len(orders) != 0 || len(st.killed) != 0) {
				t.Errorf("the earlier opening's kill of %s came to %+v, and killed %v", execution, orders, st.killed)
			}
			if o == later && execution != "exec_ended" && len(orders) != 1 {
				t.Errorf("the later opening's kill of %s came to %d orders", execution, len(orders))
			}
		}
		clear(st.killed)
	}
	if held := st.attemptsHeld(earlier); len(held) != 0 {
		t.Errorf("the earlier opening hears of %v", held)
	}
	equal(t, "what the later one hears of", st.attemptsHeld(later), []string{"exec_runs.1", "exec_child.1"})
}
