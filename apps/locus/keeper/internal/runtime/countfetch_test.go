// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
	goruntime "runtime"
	"strconv"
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

// The largest answer a host call may have, sealed: its room is the room
// every fetch's ask leaves free.
func largestAnswer() string {
	n := (hostapi.MaxAnswerBytes*3)/4 - 64
	for workerauth.SealedBytes(len(`{"v":5,"ok":""}`)+n) > hostapi.MaxAnswerBytes {
		n--
	}
	return strings.Repeat("a", n)
}

// toolCall makes the runner's tool_call through r's relay, and answers its
// answer's status.
func toolCall(r *relayRig) int {
	seq, _ := r.sendCall(call{op: "tool_call", args: map[string]any{"name": "t", "action": "read", "args": map[string]any{}}})
	return r.until("the call's answer", answerTo(seq)).Status
}

// Fetches held open, however many, leave the largest host call answer its
// room: two runners at the relay's 16 fetches each, every fetch held past
// the call's window, a call they answer nothing yet or a stream they keep
// open, and the call's answer still has its room.
func TestFetchesHeldOpenLeaveTheLargestHostCallAnswerItsRoom(t *testing.T) {
	for _, shape := range []string{"held_call", "long_stream"} {
		t.Run(shape, func(t *testing.T) {
			host := runtimetest.Start(t)
			count := answeringCount()
			up, release, holding := heldUpstream(t, shape == "long_stream")
			host.Answer("tool_call", runtimetest.Ok(largestAnswer()))
			var rigs []*relayRig
			var refs [][]uint64
			for range 2 {
				r := fetchRigOn(t, host, count, func(o *runtimetest.AttemptOptions) {
					o.Limits = map[string]any{"timeout": "90s"}
					o.Timeout = 2 * time.Minute
				})
				var mine []uint64
				for range runnerwire.MaxFetches {
					mine = append(mine, r.fetch(r.pin(up.url("/held"), "fetch", ""), "GET", "/held", nil, nil))
				}
				rigs, refs = append(rigs, r), append(refs, mine)
			}
			for range 2 * runnerwire.MaxFetches {
				select {
				case <-holding:
				case <-time.After(bounded):
					t.Fatal("the upstream did not hold every fetch")
				}
			}
			if status := toolCall(rigs[0]); status != 200 {
				t.Fatalf("the largest answer was answered %d beside %d held fetches, the count holding %d", status,
					2*runnerwire.MaxFetches, count.Held())
			}
			release()
			for i, r := range rigs {
				for _, re := range refs[i] {
					if got := r.read(re, true); got.end != "" {
						t.Fatalf("a held fetch ended %q", got.end)
					}
				}
			}
			waitFor(t, func() bool { return count.Held() == 0 })
		})
	}
}

// A pinned fetch's piece is read ahead for seven fetches at once, and the
// eighth fetch_read_bytes at a time: read-ahead leaves a larger read's piece
// room beside the answers', so seven hold it, not the eight the answers'
// room alone would leave.
func TestAPinnedFetchReadsAheadForSevenFetchesAtOnce(t *testing.T) {
	r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"timeout": "90s"} })
	up, release, holding := heldUpstream(t, false)
	var refs []uint64
	for range 8 {
		refs = append(refs, r.fetch(r.pin(up.url("/held"), "fetch", ""), "GET", "/held", nil, nil))
	}
	for range 8 {
		<-holding
	}
	ahead := int64(2 * *locusroles.Runtime.Memory.FetchReadAheadBytes)
	waitFor(t, func() bool { return r.count.Held() == 7*ahead })
	release()
	for _, re := range refs {
		r.read(re, true)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// A pinned fetch reads ahead with room for its read and the queue behind
// it, and beside them the answers' room and its next piece's, asked without
// waiting and given back at its end; and fetch_read_bytes at a time without that
// room.
func TestAPinnedFetchReadsAheadOnlyWithTheRoomItLeaves(t *testing.T) {
	ahead := int(*locusroles.Runtime.Memory.FetchReadAheadBytes)
	big := bytes.Repeat([]byte("r"), 3*ahead)
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) })
	room := int64(2*ahead + runnerwire.AnswerRoom + runnerwire.ReadAheadRoom)
	for _, c := range []struct {
		name      string
		fill      int64
		readAhead bool
	}{
		{"an empty count", 0, true},
		{"room to the byte", -room, true},
		{"one byte short", -room + 1, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"max_response_size": 2 * len(big)} })
			fill := c.fill
			if fill < 0 {
				fill += answering
			}
			full, _ := r.count.Ask(context.Background(), fill)
			got := r.read(r.fetch(r.pin(up.url("/big"), "fetch", ""), "GET", "/big", nil, nil), true)
			if got.end != "" || len(got.body) != len(big) {
				t.Fatalf("ended %q with %d bytes", got.end, len(got.body))
			}
			largest := 0
			for _, n := range got.chunks {
				largest = max(largest, n)
			}
			if c.readAhead != (largest > fetchReadBytes) {
				t.Fatalf("the largest piece was %d bytes; read ahead %v", largest, c.readAhead)
			}
			waitFor(t, func() bool { return r.count.Held() == fill })
			full.Return()
		})
	}
}

// Guests that stop reading leave the largest host call answer its room, on
// pinned and attached streams alike: past its credit window a fetch holds
// nothing of the count but a pinned one's read-ahead.
func TestGuestsThatStopReadingLeaveTheLargestHostCallAnswerItsRoom(t *testing.T) {
	host := runtimetest.Start(t)
	count := answeringCount()
	size := runnerwire.InitialCredit + 1<<20
	piece := bytes.Repeat([]byte("z"), workerauth.MaxChunkBytes)
	var frames [][]byte
	for range runnerwire.InitialCredit/len(piece) + 20 {
		frames = append(frames, append([]byte("c"), piece...))
	}
	host.Answer("attached_fetch", runtimetest.Frames(frames...))
	host.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	big := bytes.Repeat([]byte("p"), size)
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) })
	limits := func(o *runtimetest.AttemptOptions) {
		o.Limits = map[string]any{"timeout": "90s", "max_response_size": 4 * size}
		o.Timeout = 2 * time.Minute
	}
	type stopped struct {
		r      *relayRig
		refs   []uint64
		window int
	}
	var all []stopped
	last := ""
	defer func() {
		if t.Failed() {
			t.Logf("at the last look: %s", last)
		}
	}()
	// Every fetch has read its window, whoever else has stopped reading, and
	// waits for its guest.
	settle := func() {
		t.Helper()
		waitFor(t, func() bool {
			stopped := 0
			for _, state := range workerStates() {
				if state == "credit" {
					stopped++
				}
			}
			done, total := 0, 0
			for _, s := range all {
				s.r.drain()
				for _, re := range s.refs {
					total++
					if s.r.received(re) >= s.window {
						done++
					}
				}
			}
			last = fmt.Sprintf("%d of %d read their window and %d wait for their guest, the count holding %d", done, total,
				stopped, count.Held())
			return done == total && stopped == total
		})
	}
	for range 2 {
		r := fetchRigOn(t, host, count, limits)
		var refs []uint64
		for range 8 {
			refs = append(refs, r.fetch(r.pin(up.url("/big"), "fetch", ""), "GET", "/big", nil, nil))
		}
		all = append(all, stopped{r, refs, runnerwire.InitialCredit})
	}
	settle()
	t.Logf("the pinned fetches settled: %s", last)
	frameBytes := len(frames[0])
	for i := range 3 {
		r := fetchRigOn(t, host, count, limits)
		var refs []uint64
		for j := range runnerwire.MaxFetches {
			refs = append(refs, r.attached("call_"+string(rune('a'+i))+string(rune('a'+j)), "GET", "https://api.test/x", nil, nil))
		}
		all = append(all, stopped{r, refs, runnerwire.InitialCredit - frameBytes})
	}
	settle()
	t.Logf("every fetch settled: %s", last)
	if held, most := count.Held(), 7*2*int64(fetchReadAhead); held > most {
		t.Fatalf("guests that stopped reading hold %d of the count, past the %d of their read-ahead", held, most)
	}
	status := toolCall(all[0].r)
	if status != 200 {
		t.Fatalf("the largest answer was answered %d beside guests that stopped reading, the count holding %d", status, count.Held())
	}
	// Every guest reads again, and its fetch comes whole.
	var wg sync.WaitGroup
	ends := make([]map[uint64]string, len(all))
	for i, s := range all {
		wg.Add(1)
		go func() { defer wg.Done(); ends[i] = s.r.readAll(s.refs) }()
	}
	wg.Wait()
	for _, e := range ends {
		for _, end := range e {
			if end != "" {
				t.Fatalf("a fetch that read again ended %q", end)
			}
		}
	}
	waitFor(t, func() bool { return count.Held() == 0 })
}

// A pinned fetch's head, its piece and an attached fetch's frame each wait
// for room, and none by the deadline ends the fetch timeout with nothing of
// it handed on. The count is filled so the service's own calls' small
// answers still fit beside what fills it.
func TestAHeadAPieceOrAFrameWithNoRoomEndsTheFetchTimeout(t *testing.T) {
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, strings.Repeat("b", 2000)) })
	short := func(o *runtimetest.AttemptOptions) { o.Timeout = 2 * time.Second }
	for _, c := range []struct {
		name     string
		left     int64
		attached bool
	}{
		{"a head", 800, false},
		{"a piece", 4000, false},
		{"a frame", 800, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newFetchRig(t, short)
			r.host.Answer("attached_fetch", runtimetest.Frames([]byte("cframe")))
			pin := r.pin(up.url("/"), "fetch", "")
			full, _ := r.count.Ask(context.Background(), answering-c.left)
			var got fetched
			if c.attached {
				got = r.read(r.attached("call_1", "GET", "https://api.test/x", nil, nil), true)
			} else {
				got = r.read(r.fetch(pin, "GET", "/", nil, nil), true)
			}
			full.Return()
			headed := got.status != 0
			if got.end != "timeout" || len(got.body) != 0 || len(got.frames) != 0 || (!c.attached && headed == (c.name == "a head")) {
				t.Fatalf("ended %q with status %d, %d bytes, %d frames", got.end, got.status, len(got.body), len(got.frames))
			}
			waitFor(t, func() bool { return r.count.Held() == 0 })
		})
	}
}

// The service's own calls' answers wait for room, whole, as their reading
// begins, and are freed once read: a take_rate that finds none by its
// window is lost, and its fetch ends rate_limited.
func TestTheServicesOwnCallsAnswersWaitForRoom(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t)
	pin := r.pin(up.url("/"), "fetch", "")
	full, _ := r.count.Ask(context.Background(), answering)
	re := r.fetch(pin, "GET", "/", nil, nil)
	waitFor(t, func() bool { return len(r.host.Requests("take_rate")) == 1 })
	time.Sleep(300 * time.Millisecond) // sleep-ok: the rate's answer, had it room, would have let the fetch on by now
	if n := len(r.host.Requests("egress_pin")); n != 1 {
		t.Fatalf("the fetch went on past a rate whose answer had no room: CYFR was asked %d pins", n)
	}
	full.Return()
	if got := r.read(re, true); got.end != "" || string(got.body) != "reached /" {
		t.Fatalf("a fetch whose rate's answer waited for room ended %q", got.end)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// One fetch's worker's abnormal end ends that fetch fetch_failed, and its
// sibling fetch completes; the worker fails holding what the count gave it
// for its head, or for an attached fetch's frame, which is given back.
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
		held := make(chan int64, 1)
		hook := func(relay *relay, re uint64) {
			if relay == r.relay && re == target {
				held <- r.count.Held()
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
		if n := <-held; n == 0 {
			t.Fatal("the worker failed holding nothing of the count")
		}
		if !r.log.has("a fetch's worker failed") || r.log.has("a fetch worker's failure") {
			t.Fatalf("the log: %v", r.log.all())
		}
		waitFor(t, func() bool { return r.count.Held() == 0 })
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
		if status := toolCall(r); status != 200 {
			t.Fatalf("the largest answer of %s was answered %d", name, status)
		}
	}
}

// Two homes that stand still, each with the largest answer begun and no more of it
// to come, keep a third one's from it for no longer than anybody may be: what they
// were given room for ends, and its room goes to whoever waits.
func TestHomesThatStandStillKeepAThirdOnesAnswerWaitingForABoundedTime(t *testing.T) {
	const most = 15 * time.Second
	largest := []byte(`{"v":5,"ok":"` + largestAnswer() + `"}`)
	for _, c := range []struct {
		name, op string
		begins   func(r *relayRig) uint64
		over     func(r *relayRig, seq uint64)
	}{
		{"an attached fetch's refusal", "attached_fetch", func(r *relayRig) uint64 {
			return r.attached("call_paused", "GET", "https://api.test/x", nil, nil)
		}, func(r *relayRig, seq uint64) {
			if got := r.read(seq, true); got.end != "http_error" || got.refusal != nil {
				t.Errorf("a refusal that never came whole ended its fetch %q", got.end)
			}
		}},
		{"a host call's answer", "tool_call", func(r *relayRig) uint64 {
			seq, _ := r.sendCall(call{op: "tool_call", args: map[string]any{"name": "t", "action": "read", "args": map[string]any{}}})
			return seq
		}, func(r *relayRig, seq uint64) {
			if f := r.until("the call's answer", answerTo(seq)); f.Status != 0 {
				t.Errorf("an answer that never came whole was answered %d", f.Status)
			}
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			count := answeringCount()
			never := make(chan struct{})
			t.Cleanup(func() { close(never) })
			paused := map[*relayRig]uint64{}
			for range 2 {
				host := runtimetest.Start(t)
				host.Answer(c.op, runtimetest.Midway(never, runtimetest.Sealed(largest)))
				r := fetchRigOn(t, host, count, func(o *runtimetest.AttemptOptions) { o.Timeout = 10 * time.Minute })
				paused[r] = c.begins(r)
			}
			waitFor(t, func() bool { return count.Held() > 2*(int64(runnerwire.AnswerRoom)-64<<10) })
			third := runtimetest.Start(t)
			third.Answer("tool_call", runtimetest.Ok(largestAnswer()))
			r := fetchRigOn(t, third, count)
			began := time.Now()
			if status := toolCall(r); status != 200 {
				t.Fatalf("the third home's answer was answered %d after %v", status, time.Since(began))
			}
			if took := time.Since(began); took > most {
				t.Fatalf("the third home's answer waited %v", took)
			}
			for r, seq := range paused {
				c.over(r, seq)
			}
			waitFor(t, func() bool { return count.Held() == 0 })
		})
	}
}

// A home whose answers take all it may of the count, and wait for more, keeps
// no other from the largest answer.
func TestAHomeThatTakesItsShareOfTheCountLeavesAnotherItsAnswers(t *testing.T) {
	host, other := runtimetest.Start(t), runtimetest.Start(t)
	count := answeringCount()
	for _, h := range []*runtimetest.Host{host, other} {
		h.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	}
	args := map[string]any{"name": "t", "action": "read", "args": map[string]any{}}
	first := fetchRigOn(t, host, count)
	written, release := first.end.holdWrite(1)
	defer release()
	seqs := map[*relayRig]uint64{}
	seqs[first], _ = first.sendCall(call{op: "tool_call", args: args})
	<-written // its answer holds its room until its runner has read it
	for range 3 {
		r := fetchRigOn(t, host, count)
		seqs[r], _ = r.sendCall(call{op: "tool_call", args: args})
	}
	waitFor(t, func() bool { return len(host.Requests("tool_call")) == 4 })
	if status := toolCall(fetchRigOn(t, other, count)); status != 200 {
		t.Fatalf("the other home's answer was answered %d", status)
	}
	release()
	for r, seq := range seqs {
		if f := r.until("the home's own answer", answerTo(seq)); f.Status != 200 {
			t.Fatalf("an answer that waited for its home's share was answered %d", f.Status)
		}
	}
	waitFor(t, func() bool { return count.Held() == 0 })
}

// Answers asking together for several times the count are each answered
// once, one after another, as room is given back.
func TestAnswersAskingTogetherForSeveralTimesTheCountAreEachAnswered(t *testing.T) {
	r := newFetchRig(t)
	r.host.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	var seqs []uint64
	for range 4 {
		seq, _ := r.sendCall(call{op: "tool_call", args: map[string]any{"name": "t", "action": "read", "args": map[string]any{}}})
		seqs = append(seqs, seq)
	}
	for _, seq := range seqs {
		if f := r.until("an answer", answerTo(seq)); f.Status != 200 {
			t.Fatalf("an answer was answered %d", f.Status)
		}
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// A host call's answer waits for room, whole, as its reading begins, and
// none by the call's own window is an answer that did not arrive: the
// runner hears no status.
func TestAHostCallsAnswerWithNoRoomByItsWindowDidNotArrive(t *testing.T) {
	r := newFetchRig(t)
	full, _ := r.count.Ask(context.Background(), answering)
	seq, _ := r.sendCall(call{op: "renew"})
	f := r.until("the answer", answerTo(seq))
	full.Return()
	if f.Status != 0 || len(r.host.Requests("renew")) != 1 {
		t.Fatalf("an answer with no room was answered %d", f.Status)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// heldWhile is what the count holds while the relay is in its k-th write
// from the fetch start sends: the write held, the count read, the write let
// go.
func heldWhile(t *testing.T, r *relayRig, k int, start func() uint64) (int64, uint64) {
	t.Helper()
	held, release := r.end.holdWrite(k)
	defer release()
	re := start()
	select {
	case <-held:
	case <-time.After(bounded):
		t.Fatalf("the relay made no write %d within %v", k, bounded)
	}
	return r.count.Held(), re
}

// What the count gave a pinned fetch's head and its piece, and an attached
// fetch's frame, is held until the relay has written it, then given back,
// and the relay keeps none of it: each is counted while the relay is in its
// write, beside a pinned fetch's read-ahead.
func TestAHeadAPieceAndAFrameAreCountedUntilTheRelayHasWrittenThem(t *testing.T) {
	size := 3*runnerwire.ChunkBytes + 12_345
	big := bytes.Repeat([]byte("b"), size)
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) })
	ahead := int64(2 * fetchReadAhead)
	for _, c := range []struct {
		name  string
		write int
	}{{"the head", 1}, {"a piece", 2}} {
		r := newFetchRig(t, func(o *runtimetest.AttemptOptions) { o.Limits = map[string]any{"max_response_size": 2 * size} })
		pin := r.pin(up.url("/big"), "fetch", "")
		counted, re := heldWhile(t, r, c.write, func() uint64 { return r.fetch(pin, "GET", "/big", nil, nil) })
		got := r.read(re, true)
		if got.end != "" || len(got.body) != size {
			t.Fatalf("ended %q with %d bytes of %d", got.end, len(got.body), size)
		}
		want := ahead + int64(runnerwire.HeadHeld(got.headers))
		if c.write == 2 {
			want = ahead + int64(runnerwire.PieceHeld(got.chunks[0]))
		}
		if counted != want {
			t.Fatalf("%s's write was counted %d; the read-ahead and it hold %d", c.name, counted, want)
		}
		waitFor(t, func() bool { return r.count.Held() == 0 })
	}
	r := newFetchRig(t)
	piece := bytes.Repeat([]byte("z"), workerauth.MaxChunkBytes)
	frames := [][]byte{append([]byte("c"), piece...), append([]byte("c"), piece...)}
	r.host.Answer("attached_fetch", runtimetest.Frames(frames...))
	counted, re := heldWhile(t, r, 1, func() uint64 { return r.attached("call_held", "GET", "https://api.test/x", nil, nil) })
	if got := r.read(re, true); got.end != "" || len(got.frames) != 2 {
		t.Fatalf("ended %q with %d frames", got.end, len(got.frames))
	}
	if want := int64(runnerwire.Held(len(frames[0]), 1)); counted != want {
		t.Fatalf("a frame's write was counted %d; it holds %d", counted, want)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// An own call's answer holds its room, twice what it declares, until it is
// read and decoded: a take_rate whose answer is read halfway holds it.
func TestAnOwnCallsAnswerHoldsItsRoomUntilItIsRead(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t)
	pin := r.pin(up.url("/x"), "fetch", "")
	sealed, err := workerauth.SealCall(r.attempt.Keys.Seal, workerauth.Answer, r.fieldsOf(0, nil), []byte(`{"v":5,"ok":true}`))
	if err != nil {
		t.Fatal(err)
	}
	half := make(chan struct{})
	r.host.Answer("take_rate", runtimetest.Midway(half, runtimetest.Ok(true)))
	re := r.fetch(pin, "GET", "/x", nil, nil)
	want := int64(2 * len(sealed))
	waitFor(t, func() bool { return r.count.Held() == want })
	close(half)
	if got := r.read(re, true); got.end != "" || string(got.body) != "reached /x" {
		t.Fatalf("ended %q with %q", got.end, got.body)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// workerStates is each fetch worker's goroutine and where it is parked:
// credit, waiting for its guest to read; ask, waiting for the count's room;
// tell, handing its relay a word; or running.
func workerStates() map[int64]string {
	buf := make([]byte, 1<<24)
	states := map[int64]string{}
	for _, g := range strings.Split(string(buf[:goruntime.Stack(buf, true)]), "\n\n") {
		if !strings.Contains(g, "internal/runtime.(*relayState).pinnedFetch(") &&
			!strings.Contains(g, "internal/runtime.(*relayState).attachedFetch(") {
			continue
		}
		state := "running"
		switch {
		case strings.Contains(g, "internal/runtime.(*relayState).credited("):
			state = "credit"
		case strings.Contains(g, "internal/count.(*Count).ask("):
			state = "ask"
		case strings.Contains(g, "internal/runtime.(*relayState).tell("):
			state = "tell"
		}
		states[stackID(g)] = state
	}
	return states
}

// stackID is the id a goroutine's stack begins with: goroutine N [...].
func stackID(stack string) int64 {
	fields := strings.Fields(stack)
	if len(fields) < 2 {
		return -1
	}
	id, _ := strconv.ParseInt(fields[1], 10, 64)
	return id
}

// Nothing of a relay runs once its end is told: its fetches' workers, which
// its end stops, have ended by then, whatever they waited on (an upstream
// that holds its answer, a guest that stopped reading, the count's room),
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
	if states := workerStates(); len(states) != 0 {
		t.Fatalf("%d of its workers ran past the relay's end: %v", len(states), states)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}
