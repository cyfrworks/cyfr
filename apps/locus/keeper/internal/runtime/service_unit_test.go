// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"fmt"
	"net"
	"net/http"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/locuspool"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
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
// first; one remembered again keeps its place and takes its new stamp, and
// one forgotten leaves it.
func TestTheServiceRemembersTheLastTenThousandIdsTheOldestDroppedFirst(t *testing.T) {
	m := newMemory(remembered)
	if remembered != 10_000 {
		t.Fatalf("the service remembers %d", remembered)
	}
	for i := 0; i <= remembered; i++ {
		m.remember(fmt.Sprintf("exec_%d", i), i)
	}
	if m.has("exec_0") || !m.has("exec_1") || !m.has(fmt.Sprintf("exec_%d", remembered)) || len(m.ids) != remembered {
		t.Fatalf("held %d; exec_0 %v", len(m.ids), m.has("exec_0"))
	}
	m.remember("exec_1", 99_999)
	if stamp, _ := m.stamp("exec_1"); stamp != 99_999 {
		t.Fatalf("a stamp remembered again is %d", stamp)
	}
	m.remember("exec_new", 0)
	if m.has("exec_1") || !m.has("exec_2") {
		t.Fatal("an id remembered again lost its place")
	}
	m.forget("exec_2")
	m.remember("exec_newer", 0)
	if m.has("exec_2") || !m.has("exec_3") || len(m.ids) != remembered {
		t.Fatalf("after a forget: held %d, exec_3 %v", len(m.ids), m.has("exec_3"))
	}
}

// A pool request declaring a body past the bound is refused 413 before a
// byte of it is sent, its connection closed.
func TestAPoolBodyDeclaredPastItsBoundIsRefusedBeforeAByteIsSent(t *testing.T) {
	key := runtimetest.NewServiceKey(t, testService)
	addr, _ := bareListener(t, key.Hex, &reportKeeper{})
	body := make([]byte, locuspool.MaxRequestBytes+1)
	worker, _ := macenvelope.DecodeRoot(key.Hex)
	signed := poolHeader(t, macenvelope.Label("runtime")+"/pool", locuspool.HeldPoolKey(worker), time.Now().UnixMilli(), body)
	c, err := net.Dial("tcp4", addr)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if _, err := fmt.Fprintf(c, "POST %s HTTP/1.1\r\nHost: worker\r\nContent-Length: %d\r\nX-Cyfr-Auth: %s\r\n\r\n", locuspool.Route, len(body), signed); err != nil {
		t.Fatal(err)
	}
	_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil || resp.StatusCode != 413 || !resp.Close {
		t.Fatalf("answered %+v, %v", resp, err)
	}
}

// A start a kill reached while its take was answered, the answer naming a
// runner, never runs: that runner is tainted under the start's execution
// with no grace, and the start answers unavailable (Elixir's taken/3). Run
// on the service's state alone, its pool a mailbox the test reads.
func TestAKilledStartWhoseTakeIsAnsweredWithARunnerTaintsItAndIsUnavailable(t *testing.T) {
	pool := &Pool{box: newMailbox[poolMsg](), done: make(chan struct{})}
	st := &serviceState{
		s:    &Service{o: ServiceOptions{ReleaseGraceMs: 2000, Log: &testLog{}}, pool: pool, box: newMailbox[serviceMsg]()},
		held: map[*Handle]*holding{}, roots: map[string]*Handle{}, starting: map[string]*start{},
		takes: map[int]*start{}, assigning: map[*Handle]*assigning{}, refusing: map[*Handle]*start{}, killed: map[string]bool{},
		ended: newMemory(remembered), offered: newMemory(remembered),
	}
	s := &start{work: Work{Assignment: assignment.Assignment{ExecutionID: "exec_k", AthanorID: "ath_k"}, Deadline: time.Now().Add(time.Minute)},
		reply: make(chan startAnswer, 1), resend: true}
	st.onStart(s)
	if !st.onKill("exec_k") {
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
// held: the kill came first (a stated difference; Elixir answers that start
// no_memory with its held at the assign's answer, and the kill then finds
// no start).
func TestAKillBetweenARefusedPlacesAnswerAndThePoolsWordLeavesTheStartUnavailable(t *testing.T) {
	pool := &Pool{box: newMailbox[poolMsg](), done: make(chan struct{})}
	st := &serviceState{
		s:    &Service{o: ServiceOptions{ReleaseGraceMs: 2000, Log: &testLog{}}, pool: pool, box: newMailbox[serviceMsg]()},
		held: map[*Handle]*holding{}, roots: map[string]*Handle{}, starting: map[string]*start{},
		takes: map[int]*start{}, assigning: map[*Handle]*assigning{}, refusing: map[*Handle]*start{}, killed: map[string]bool{},
		ended: newMemory(remembered), offered: newMemory(remembered),
	}
	s := &start{work: Work{Assignment: assignment.Assignment{ExecutionID: "exec_r", AthanorID: "ath_r"}, Deadline: time.Now().Add(time.Minute)},
		reply: make(chan startAnswer, 1), resend: true}
	st.onStart(s)
	runner := &Handle{id: "runner_r", cmds: newMailbox[handleCmd](), done: make(chan struct{})}
	st.onPool(PoolEvent{Kind: PoolTaken, Label: s.label, Runner: runner})
	st.onAssigned(assignDone{runner: runner, err: &Unsent{Reason: refusedPlace + "no_memory"}})
	if !st.onKill("exec_r") {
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
