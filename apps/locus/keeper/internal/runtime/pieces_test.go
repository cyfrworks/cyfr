// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	goruntime "runtime"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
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
	never := make(chan struct{})
	defer close(never)
	paused := runtimetest.Midway(never, runtimetest.Ok(largestAnswer()))
	refused := runtimetest.Midway(never, runtimetest.Refuse("destination_mismatch", nil))
	for range 6 {
		host := runtimetest.Start(t)
		host.Answer("tool_call", paused)
		host.Answer("attached_fetch", refused)
		r := fetchRigOn(t, host, func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute })
		for i := range 4 {
			r.until("an answer's first piece", answerTo(r.toolCall()))
			r.attached("call_paused_"+string(rune('a'+i)), "GET", "https://api.test/x", nil, nil)
		}
	}
	host := runtimetest.Start(t)
	host.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	r := fetchRigOn(t, host)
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
	for _, h := range []*runtimetest.Host{host, other} {
		h.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	}
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(bytes.Repeat([]byte("p"), 1<<19)) })
	r := fetchRigOn(t, host)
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
		o := fetchRigOn(t, h)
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

// childOf is a child of r's run for its host to admit, its input as the home writes
// it: args in the call's document.
func (r *relayRig) childOf(argument string, options ...func(*runtimetest.AttemptOptions)) (runtimetest.Attempt, runtimetest.Answer) {
	r.t.Helper()
	input, err := wirejson.Write(map[string]any{"function": "compute", "args": map[string]any{"input": argument}})
	if err != nil {
		r.t.Fatal(err)
	}
	o := runtimetest.AttemptOptions{Parent: &r.attempt, Reagent: []byte("child"), Input: input}
	for _, option := range options {
		option(&o)
	}
	child := r.host.Attempt(o)
	return child, runtimetest.Admitted(r.t, r.attempt, child)
}

// admits asks for a child's admission as r's run would, and answers the call's seq.
func (r *relayRig) admits(key string) uint64 {
	r.t.Helper()
	seq, _ := r.sendCall(call{op: "admit_child", args: map[string]any{"args": map[string]any{}, "child_key": key,
		"function": "compute", "need": nil, "reference": "r:local.child:0.1.0"}})
	return seq
}

// runs has the admitted child make a call of its own, which its relay answers.
func (r *relayRig) runs(child runtimetest.Attempt) {
	r.t.Helper()
	end := *r
	end.attempt = child
	if err := r.end.channel.Admit(child.Assignment.Attempt); err != nil {
		r.t.Fatal(err)
	}
	seq, _ := end.sendCall(call{op: "renew"})
	if got := r.answered(seq); got.status != 200 {
		r.t.Fatalf("the child's first call was answered %+v", got)
	}
}

// What admits a child comes to its runner in pieces, like any answer, and the child
// runs: with an input that doubles as it is written into it, with one near the most a
// home may answer, and where what admits it is long, for the many addresses it may
// reach.
func TestAnAdmittedChildArrivesHoweverLongWhatAdmitsItIs(t *testing.T) {
	domains := make([]any, 900)
	for i := range domains {
		domains[i] = strings.Repeat("a", 20) + strconv.Itoa(i) + ".test"
	}
	for name, c := range map[string]struct {
		argument string
		egress   map[string]any
		least    int
	}{
		"small":                       {"a", nil, 0},
		"an input that doubles":       {strings.Repeat(`\`, 300_000), nil, 1_600_000},
		"near the most":               {strings.Repeat("a", 3_800_000), nil, 5_000_000},
		"many addresses":              {"a", map[string]any{"domains": domains, "methods": []any{"GET"}, "schemes": []any{"https"}, "private_ips": []any{}}, 40_000},
		"many addresses and an input": {strings.Repeat("a", 900_000), map[string]any{"domains": domains, "methods": []any{"GET"}, "schemes": []any{"https"}, "private_ips": []any{}}, 1_200_000},
	} {
		t.Run(name, func(t *testing.T) {
			r := newRelayRig(t)
			child, admission := r.childOf(c.argument, func(o *runtimetest.AttemptOptions) { o.Egress = c.egress })
			r.host.Answer("admit_child", admission)
			got := r.answered(r.admits("ck_1"))
			if got.status != 200 || got.bytes < c.least || got.longest > runnerwire.MaxPieceBytes {
				t.Fatalf("what admits the child came as %+v", got)
			}
			r.runs(child)
		})
	}
}

// Children whose admission began and never comes whole, and ones whose runner takes
// nothing, keep no other child from starting: of the same run, of another run of the
// home's, or of another home, however many homes have some.
func TestAdmissionsThatStandStillKeepNobodyWaiting(t *testing.T) {
	never := make(chan struct{})
	defer close(never)
	input := strings.Repeat("a", 700_000)
	stands := func(h *runtimetest.Host) *relayRig {
		r := fetchRigOn(t, h, func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute })
		child, admission := r.childOf(input)
		_ = child
		h.Answer("admit_child", runtimetest.Midway(never, admission))
		for i := range 8 {
			r.until("the first piece of what never comes whole", answerTo(r.admits("ck_"+strconv.Itoa(i))))
		}
		return r
	}
	host := runtimetest.Start(t)
	same := stands(host)
	for range 5 {
		stands(runtimetest.Start(t))
	}
	for range 4 {
		r := fetchRigOn(t, host)
		_, admission := r.childOf(input)
		host.Answer("admit_child", admission)
		written, release := r.end.holdWrite(1)
		defer release()
		r.admits("ck_1")
		<-written
	}
	for name, r := range map[string]*relayRig{"the same run": same, "another run of the home's": fetchRigOn(t, host),
		"another home's": fetchRigOn(t, runtimetest.Start(t))} {
		child, admission := r.childOf(input)
		r.host.Answer("admit_child", admission)
		began := time.Now()
		if got := r.answered(r.admits("ck_healthy")); got.status != 200 || got.bytes < len(input) {
			t.Fatalf("%s's child: %+v", name, got)
		}
		r.runs(child)
		if took := time.Since(began); took > 5*time.Second {
			t.Fatalf("%s's child waited %v", name, took)
		}
	}
}

// What admits a child is believed only as it was sealed for the call, and only where it
// is beside an answer: anything else admits nobody, and the runner has it all the same.
func TestAnAdmissionThatWasNotSealedSoAdmitsNobody(t *testing.T) {
	seal := func(r *relayRig, half workerauth.Direction, fields macenvelope.Message, value map[string]any) string {
		plain, err := wirejson.Write(workerwire.Ok(value))
		if err != nil {
			t.Fatal(err)
		}
		sealed, err := workerauth.SealCall(r.attempt.Keys.Seal, half, fields, plain)
		if err != nil {
			t.Fatal(err)
		}
		return sealed
	}
	other := map[bool]string{true: "B", false: "A"}
	for name, says := range map[string]func(admits, answer, asAnswer string) string{
		"as a home does": func(admits, answer, _ string) string { return admits + "." + answer },
		"changed": func(admits, answer, _ string) string {
			return admits[:60] + other[admits[60] == 'A'] + admits[61:] + "." + answer
		},
		"cut short":           func(admits, answer, _ string) string { return admits[:len(admits)-4] + "." + answer },
		"sealed as an answer": func(_, answer, asAnswer string) string { return asAnswer + "." + answer },
		"with no answer":      func(admits, _, _ string) string { return admits },
	} {
		t.Run(name, func(t *testing.T) {
			r := newRelayRig(t)
			child, admission := r.childOf("a")
			admits, beside := admission.Admission()
			r.host.Script("admit_child", func(_ map[string]any, c runtimetest.Call) runtimetest.Answer {
				return runtimetest.Status(200, []byte(says(seal(r, workerauth.Admits, c.Fields, admits),
					seal(r, workerauth.Answer, c.Fields, beside), seal(r, workerauth.Answer, c.Fields, admits))))
			})
			if got := r.answered(r.admits("ck_1")); got.status != 200 {
				t.Fatalf("the answer came as %+v", got)
			}
			end := *r
			end.attempt = child
			if err := r.end.channel.Admit(child.Assignment.Attempt); err != nil {
				t.Fatal(err)
			}
			seq, _ := end.sendCall(call{op: "renew"})
			f := r.until("the child's answer or the close", func(f runnerwire.Frame) bool { return isClose(f) || answerTo(seq)(f) })
			if admitted := f.Kind == runnerwire.KindHostAnswer; admitted != (name == "as a home does") {
				t.Fatalf("the child's first call: %v", f)
			}
		})
	}
}

// What an attached fetch has is taken from its home as its runner's turn comes: of a
// runner that takes nothing, only the piece it is being handed, however many of its
// fetches have a refusal or a frame to hand on; and all of it comes once it takes.
func TestWhatARunnerDoesNotTakeStaysWithItsHome(t *testing.T) {
	const each = 48 << 10
	host := runtimetest.Start(t)
	r := fetchRigOn(t, host)
	var asked, gone atomic.Int64
	reach(t, openingOf(t, host), answers(func(a *stream.Asked) {
		_, _ = a.Question(a.Context(), func() {})
		body := bytes.Repeat([]byte("r"), each)
		if asked.Add(1)%2 == 0 {
			_ = a.Begin(200, nil)
			body = append([]byte{0, 0, each >> 8, 0, 'c'}, body[:each-1]...)
		} else {
			_ = a.Begin(200, locusstream.Counted(each))
		}
		if a.Write(context.Background(), body) == nil {
			gone.Add(1)
		}
		_ = a.End()
	}))
	written, release := r.end.holdWrite(1)
	defer release()
	var refs []uint64
	for i := range 12 {
		refs = append(refs, r.attached("call_"+strconv.Itoa(i), "GET", "https://api.test/x", nil, nil))
	}
	<-written
	waitFor(t, func() bool { return asked.Load() == int64(len(refs)) && parked("inTurn") == len(refs) })
	if n, held := gone.Load(), parked("tell"); n != 0 || held != 1 {
		t.Fatalf("the home was rid of %d answers, and %d pieces are held for one runner that takes nothing", n, held)
	}
	release()
	for _, re := range refs {
		got := r.read(re, true)
		whole := len(got.frames) == 1 && len(got.frames[0]) == each && got.end == "" ||
			got.refusal != nil && len(got.refusal.Body) == each && got.refusal.Header != "" && got.end == "refused"
		if !whole {
			t.Fatalf("a fetch ended %q with %d frames and the refusal %v", got.end, len(got.frames), got.refusal)
		}
	}
}

// A relay that closes its channel ends, whether or not its runner takes anything.
func TestARelayEndsWhetherOrNotItsRunnerTakesAnything(t *testing.T) {
	r := newRelayRig(t)
	r.host.Answer("tool_call", runtimetest.Ok("said"))
	written, release := r.end.holdWrite(1)
	defer release()
	r.toolCall()
	<-written
	r.send(call{op: "take_rate", args: map[string]any{"bucket": "b"}})
	select {
	case <-r.relay.done:
	case <-time.After(keeperclient.WriteBound + 5*time.Second):
		t.Fatal("the relay waits for a runner that takes nothing")
	}
	if r.relay.cause == nil || r.relay.cause.Error() != "closed: take_rate" {
		t.Fatalf("the relay ended for %v", r.relay.cause)
	}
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
// four runners with as many fetches open as they have places for, every one past its credit window
// and never read again, and a fetch and the largest answer still come to a run
// of their home's and to one of another's, long before the first four's deadline.
func TestRunsThatStopReadingKeepNobodyWaiting(t *testing.T) {
	host, other := runtimetest.Start(t), runtimetest.Start(t)
	big := bytes.Repeat([]byte("p"), 2*runnerwire.InitialCredit)
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) })
	limits := func(o *runtimetest.AttemptOptions) {
		o.Limits = map[string]any{"timeout": "90s", "max_response_size": 2 * len(big)}
		o.Timeout = 10 * time.Minute
	}
	for range 4 {
		r := fetchRigOn(t, host, limits)
		var refs []uint64
		for range runnerwire.ConnectionPlaces / runnerwire.PlainPlaces {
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
		r := fetchRigOn(t, home, limits)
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

// What a fetch asked with is let go of once it was sent, however long its answer is
// waited for: a pinned one's body, and an attached one's call.
func TestWhatAFetchAskedWithIsLetGoOnceItWasSent(t *testing.T) {
	const fetches, body = 12, 500 << 10
	never := make(chan struct{})
	defer close(never)
	var came atomic.Int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		_, _ = io.Copy(io.Discard, req.Body)
		came.Add(1)
		select {
		case <-never:
		case <-req.Context().Done():
		}
	}))
	t.Cleanup(srv.CloseClientConnections)
	host := runtimetest.Start(t)
	long := func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute }
	direct, attached := fetchRigOn(t, host, long), fetchRigOn(t, runtimetest.Start(t), long)
	reach(t, openingOf(t, attached.host), answers(func(a *stream.Asked) {
		_, _ = a.Question(a.Context(), func() {})
		came.Add(1)
		<-never
	}))
	url := "http://api.test:" + srv.URL[strings.LastIndex(srv.URL, ":")+1:] + "/x"
	sent := bytes.Repeat([]byte("b"), body)
	held := func() uint64 {
		goruntime.GC()
		goruntime.GC()
		var m goruntime.MemStats
		goruntime.ReadMemStats(&m)
		return m.HeapAlloc
	}
	before := held()
	for i := range fetches {
		direct.fetch(direct.pin(url, "fetch", ""), "POST", "/x", nil, sent)
		attached.attached("call_"+strconv.Itoa(i), "POST", "https://api.test/x", nil, sent)
	}
	waitFor(t, func() bool { direct.drain(); return came.Load() == 2*fetches })
	waitFor(t, func() bool { return held() < before+2*fetches*body/4 })
}

// A runner that did not take the last of what was for its work is given no other, and
// one that does so in time is.
func TestARunnerIsGivenItsNextWorkOnceItTookTheLast(t *testing.T) {
	r := newRelayRig(t)
	r.host.Answer("tool_call", runtimetest.Ok("said"))
	bind := func() (error, time.Duration) {
		next := r.host.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: []byte("reagent")})
		began := time.Now()
		err := r.relay.bind(&binding{assignment: next.Assignment, keys: next.Keys, opening: openingOf(t, r.host)}, keeperclient.WriteBound)
		return err, time.Since(began)
	}
	written, release := r.end.holdWrite(1)
	defer release()
	seq := r.toolCall()
	<-written
	if err, took := bind(); !errors.Is(err, errUntaken) || took < keeperclient.WriteBound || took > keeperclient.WriteBound+3*time.Second {
		t.Fatalf("a runner that takes nothing was given work: %v, after %v", err, took)
	}
	time.AfterFunc(500*time.Millisecond, release)
	if err, _ := bind(); err != nil {
		t.Fatalf("a runner that took the last was refused work: %v", err)
	}
	if got := r.answered(seq); got.status != 200 {
		t.Fatalf("the last of its work was %+v", got)
	}
}
