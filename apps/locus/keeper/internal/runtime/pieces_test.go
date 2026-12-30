// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"io"
	"net/http"
	goruntime "runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/locusroles"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// heldUpstream holds every request until release closes: a call it answers
// with nothing until then (held), or a stream whose head and first bytes it
// sends at once (stream). holding has a value for each request it holds.
func heldUpstream(t *testing.T, stream bool) (*upstream, func(), chan struct{}) {
	t.Helper()
	release, holding := make(chan struct{}), make(chan struct{}, 64)
	var once sync.Once
	free := func() { once.Do(func() { close(release) }) }
	t.Cleanup(free)
	up := serveUpstream(t, func(w http.ResponseWriter, req *http.Request) {
		if stream {
			_, _ = io.WriteString(w, "first")
			w.(http.Flusher).Flush()
		}
		holding <- struct{}{}
		select {
		case <-release:
		case <-req.Context().Done():
		}
		_, _ = io.WriteString(w, "last")
	})
	return up, free, holding
}

// largestAnswer is the largest answer a host call may have, once it is sealed
// largestSealed long.
func largestAnswer() string {
	n := (hostapi.MaxAnswerBytes*3)/4 - 64
	for workerauth.SealedBytes(len(`{"v":5,"ok":""}`)+n) > hostapi.MaxAnswerBytes {
		n--
	}
	return strings.Repeat("a", n)
}

var largestSealed = workerauth.SealedBytes(len(`{"v":5,"ok":""}`) + len(largestAnswer()))

// toolCall makes the runner's tool_call through r's relay, and answers its seq.
func (r *relayRig) toolCall() uint64 {
	r.t.Helper()
	seq, _ := r.sendCall(call{op: "tool_call", args: map[string]any{"name": "t", "action": "read", "args": map[string]any{}}})
	return seq
}

// answer is what a host call was answered: no status where no answer arrived whole.
type answer struct{ status, bytes, pieces, longest int }

// answered reads the answer to the call seq to its end.
func (r *relayRig) answered(seq uint64) (got answer) {
	r.t.Helper()
	for {
		f := r.until("an answer's next piece", answerTo(seq))
		if f.Status == 0 && len(f.Body) == 0 {
			return answer{}
		}
		if f.Status != 0 {
			got.status = f.Status
		}
		got.pieces++
		got.bytes += len(f.Body)
		got.longest = max(got.longest, len(f.Body))
		if f.Left == 0 {
			return got
		}
	}
}

// parked is how many goroutines are in the relay's method of the name.
func parked(method string) (n int) {
	buf := make([]byte, 1<<24)
	for _, g := range strings.Split(string(buf[:goruntime.Stack(buf, true)]), "\n\n") {
		if strings.Contains(g, "internal/runtime.(*relayState)."+method+"(") {
			n++
		}
	}
	return n
}

// An answer is handed to the runner as it comes, in pieces: all of it, however
// long it is, and however slowly it comes within its call's window.
func TestAnAnswerIsHandedOnAsItComes(t *testing.T) {
	r := newRelayRig(t)
	r.host.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	got := r.answered(r.toolCall())
	if got.status != 200 || got.bytes != largestSealed || got.longest > runnerwire.MaxPieceBytes || got.pieces < largestSealed/runnerwire.MaxPieceBytes {
		t.Fatalf("the largest answer came as %+v; it is %d long", got, largestSealed)
	}
	// Twelve seconds of a piece every two: longer than anything that stands still
	// is waited for anywhere here.
	const text = "steadily"
	r.host.Answer("tool_call", runtimetest.Paced(6, 2*time.Second, runtimetest.Ok(text)))
	began := time.Now()
	got = r.answered(r.toolCall())
	if took := time.Since(began); got.status != 200 || got.bytes != workerauth.SealedBytes(len(`{"v":5,"ok":""}`)+len(text)) || took < 9*time.Second {
		t.Fatalf("an answer that came steadily for %v came as %+v", took, got)
	}
}

// An answer that began and never comes whole is none: its runner hears that by the
// call's own window, or as the home lets go of it, whatever of it it has.
func TestAnAnswerThatNeverComesWholeDidNotArrive(t *testing.T) {
	r := newRelayRig(t)
	never := make(chan struct{})
	defer close(never)
	r.host.Answer("tool_call", runtimetest.Midway(never, runtimetest.Ok(largestAnswer())))
	seq := r.toolCall()
	if f := r.until("the answer's first piece", answerTo(seq)); f.Status != 200 || f.Left == 0 {
		t.Fatalf("the answer began as %v", f)
	}
	r.host.Drop()
	if got := r.answered(seq); got.status != 0 {
		t.Fatalf("an answer that never came whole was answered %+v", got)
	}
}

// Homes that stand still, however many, each with answers begun and no more of them
// to come, keep no other home waiting.
func TestHomesThatStandStillKeepNobodyWaiting(t *testing.T) {
	count := answeringCount()
	never := make(chan struct{})
	defer close(never)
	paused := runtimetest.Midway(never, runtimetest.Ok(largestAnswer()))
	refused := runtimetest.Midway(never, runtimetest.Refuse("destination_mismatch", nil))
	for range 6 {
		host := runtimetest.Start(t)
		host.Answer("tool_call", paused)
		host.Answer("attached_fetch", refused)
		r := fetchRigOn(t, host, count, func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute })
		for i := range 4 {
			r.until("an answer's first piece", answerTo(r.toolCall()))
			r.attached("call_paused_"+string(rune('a'+i)), "GET", "https://api.test/x", nil, nil)
		}
	}
	host := runtimetest.Start(t)
	host.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	r := fetchRigOn(t, host, count)
	began := time.Now()
	if got := r.answered(r.toolCall()); got.status != 200 || got.bytes != largestSealed {
		t.Fatalf("another home's answer was answered %+v", got)
	}
	if took := time.Since(began); took > 5*time.Second {
		t.Fatalf("another home's answer took %v", took)
	}
}

// A runner that takes nothing has one piece held for it, of all that comes for it,
// for as long as it lives, and keeps no other runner waiting, of its own home or of
// another; what it takes at last is whole.
func TestARunnerThatTakesNothingHasOnePieceAndKeepsNobodyWaiting(t *testing.T) {
	host, other := runtimetest.Start(t), runtimetest.Start(t)
	count := answeringCount()
	for _, h := range []*runtimetest.Host{host, other} {
		h.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	}
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(bytes.Repeat([]byte("p"), 1<<19)) })
	r := fetchRigOn(t, host, count)
	pin := r.pin(up.url("/x"), "fetch", "")
	written, release := r.end.holdWrite(1)
	defer release()
	var seqs []uint64
	for range 8 {
		seqs = append(seqs, r.toolCall())
	}
	fetch := r.fetch(pin, "GET", "/x", nil, nil)
	if n := len(<-written); n > 2*runnerwire.MaxPieceBytes {
		t.Fatalf("the relay writes %d bytes at once", n)
	}
	waitFor(t, func() bool { return parked("inTurn") >= len(seqs) })
	if n := parked("hand") + parked("tell"); n != 1 {
		t.Fatalf("%d pieces are held for one runner", n)
	}
	for name, h := range map[string]*runtimetest.Host{"its home's other runner": host, "another home's": other} {
		o := fetchRigOn(t, h, count)
		if got := o.answered(o.toolCall()); got.status != 200 || got.bytes != largestSealed {
			t.Fatalf("%s answer was %+v", name, got)
		}
	}
	release()
	for _, seq := range seqs {
		if got := r.answered(seq); got.status != 200 || got.bytes != largestSealed {
			t.Fatalf("an answer that waited for its turn was %+v", got)
		}
	}
	if got := r.read(fetch, true); got.end != "" || len(got.body) != 1<<19 {
		t.Fatalf("a fetch that waited for its turn ended %q with %d bytes", got.end, len(got.body))
	}
}

// A child's admission is read whole before its runner has any of it, within its
// home's share: a home whose runners take none of theirs keeps no other home's
// child from starting, and no answer waiting.
func TestAdmissionsAreReadWholeWithinTheirHomesShare(t *testing.T) {
	host, other := runtimetest.Start(t), runtimetest.Start(t)
	count := answeringCount()
	input := []byte(`{"function":"compute","args":{"input":"` + strings.Repeat("a", 700_000) + `"}}`)
	admits := func(h *runtimetest.Host) (*relayRig, runtimetest.Attempt) {
		r := fetchRigOn(t, h, count)
		child := h.Attempt(runtimetest.AttemptOptions{Parent: &r.attempt, Reagent: []byte("child"), Input: input})
		h.Answer("admit_child", runtimetest.Admitted(t, r.attempt, child))
		return r, child
	}
	asks := func(r *relayRig) uint64 {
		seq, _ := r.sendCall(call{op: "admit_child", args: map[string]any{"args": map[string]any{}, "child_key": "ck_1",
			"function": "compute", "need": nil, "reference": "r:local.child:0.1.0"}})
		return seq
	}
	share := int64(*locusroles.Runtime.Memory.AnsweringShare)
	for range 4 {
		r, _ := admits(host)
		_, release := r.end.holdWrite(1)
		defer release()
		asks(r)
		waitFor(t, func() bool { return count.Held() > 0 })
	}
	waitFor(t, func() bool { return len(host.Requests("admit_child")) == 4 })
	time.Sleep(200 * time.Millisecond) // sleep-ok: time for the others to take what they could
	if held := count.Held(); held > share {
		t.Fatalf("a home's admissions hold %d, past its share of %d", held, share)
	}
	r, child := admits(other)
	if got := r.answered(asks(r)); got.status != 200 || got.pieces < len(input)/runnerwire.MaxPieceBytes {
		t.Fatalf("another home's admission was %+v", got)
	}
	childEnd := *r
	childEnd.attempt = child
	if err := r.end.channel.Admit(child.Assignment.Attempt); err != nil {
		t.Fatal(err)
	}
	seq, _ := childEnd.sendCall(call{op: "renew"})
	if got := r.answered(seq); got.status != 200 {
		t.Fatalf("the child's first call was answered %+v", got)
	}
	waitFor(t, func() bool { return count.Held() <= share })
}

// One fetch's worker's abnormal end ends that fetch fetch_failed, and its
// sibling fetch completes; the worker fails in the relay's turn, with its head or
// an attached fetch's frame, and the turn is the next one's.
func TestOneFetchWorkersAbnormalEndEndsItAloneFetchFailed(t *testing.T) {
	up := serveUpstream(t, reached)
	t.Cleanup(func() { workerTells.Store(nil) })
	for _, attached := range []bool{false, true} {
		r := newFetchRig(t)
		if attached {
			r.host.Answer("attached_fetch", runtimetest.Frames([]byte("cframe")))
		}
		failing := r.pin(up.url("/one"), "fetch", "")
		sibling := r.pin(up.url("/two"), "fetch", "")
		target := r.end.sent
		inTurn := make(chan int, 1)
		hook := func(relay *relay, re uint64) {
			if relay == r.relay && re == target {
				inTurn <- parked("inTurn")
				panic("a fetch worker's failure")
			}
		}
		workerTells.Store(&hook)
		var one uint64
		if attached {
			one = r.attached("call_one", "GET", "https://api.test/one", nil, nil)
		} else {
			one = r.fetch(failing, "GET", "/one", nil, nil)
		}
		two := r.fetch(sibling, "GET", "/two", nil, nil)
		if got := r.read(one, true); got.end != "fetch_failed" {
			t.Fatalf("the failed worker's fetch ended %q", got.end)
		}
		workerTells.Store(nil)
		if got := r.read(two, true); got.end != "" || string(got.body) != "reached /two" {
			t.Fatalf("its sibling ended %q", got.end)
		}
		if n := <-inTurn; n == 0 {
			t.Fatal("the worker failed outside the relay's turn")
		}
		if !r.log.has("a fetch's worker failed") || r.log.has("a fetch worker's failure") {
			t.Fatalf("the log: %v", r.log.all())
		}
	}
}

// Runs that stop reading keep nobody waiting, of their own home or of another:
// four runners at the relay's 16 fetches each, every one past its credit window
// and never read again, and a fetch and the largest answer still come to a run
// of their home's and to one of another's, long before the first four's deadline.
func TestRunsThatStopReadingKeepNobodyWaiting(t *testing.T) {
	host, other := runtimetest.Start(t), runtimetest.Start(t)
	count := answeringCount()
	big := bytes.Repeat([]byte("p"), 2*runnerwire.InitialCredit)
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) })
	limits := func(o *runtimetest.AttemptOptions) {
		o.Limits = map[string]any{"timeout": "90s", "max_response_size": 2 * len(big)}
		o.Timeout = 10 * time.Minute
	}
	for range 4 {
		r := fetchRigOn(t, host, count, limits)
		var refs []uint64
		for range runnerwire.MaxFetches {
			refs = append(refs, r.fetch(r.pin(up.url("/big"), "fetch", ""), "GET", "/big", nil, nil))
		}
		waitFor(t, func() bool {
			r.drain()
			for _, re := range refs {
				if r.received(re) < runnerwire.InitialCredit {
					return false
				}
			}
			return true
		})
	}
	for name, home := range map[string]*runtimetest.Host{"their own home": host, "another home": other} {
		home.Answer("tool_call", runtimetest.Ok(largestAnswer()))
		r := fetchRigOn(t, home, count, limits)
		if got := r.read(r.fetch(r.pin(up.url("/big"), "fetch", ""), "GET", "/big", nil, nil), true); got.end != "" || len(got.body) != len(big) {
			t.Fatalf("a fetch of %s ended %q with %d bytes of %d", name, got.end, len(got.body), len(big))
		}
		if got := r.answered(r.toolCall()); got.status != 200 || got.bytes != largestSealed {
			t.Fatalf("the largest answer of %s was answered %+v", name, got)
		}
	}
}

// Nothing of a relay runs once its end is told: its fetches' workers, which
// its end stops, have ended by then, whatever they waited on (an upstream
// that holds its answer, a guest that stopped reading),
// so a test's cleanup, which waits for the relay's end, leaves no worker
// running into the next test.
func TestARelaysEndWaitsForItsWorkers(t *testing.T) {
	up, release, holding := heldUpstream(t, true)
	defer release()
	big := bytes.Repeat([]byte("b"), 2*runnerwire.InitialCredit)
	bigUp := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) })
	r := newFetchRig(t, func(o *runtimetest.AttemptOptions) {
		o.Limits = map[string]any{"max_response_size": 4 * len(big)}
		o.Timeout = 2 * time.Minute
	})
	for range 3 {
		r.fetch(r.pin(up.url("/held"), "fetch", ""), "GET", "/held", nil, nil)
	}
	stalled := r.fetch(r.pin(bigUp.url("/big"), "fetch", ""), "GET", "/big", nil, nil)
	for range 3 {
		<-holding
	}
	waitFor(t, func() bool { r.drain(); return r.received(stalled) >= runnerwire.InitialCredit })
	r.relay.stop()
	<-r.relay.done
	if n := parked("pinnedFetch") + parked("attachedFetch"); n != 0 {
		t.Fatalf("%d of its workers ran past the relay's end", n)
	}
}
