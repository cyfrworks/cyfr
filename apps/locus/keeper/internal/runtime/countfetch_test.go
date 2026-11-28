// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"net/http"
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

// An ask that leaves room is granted only while that much stays free
// beside it, behind every ask that leaves none, and one past the bound with
// what it leaves is refused at once.
func TestAnAskThatLeavesRoomIsGrantedOnlyWhileThatMuchStaysFree(t *testing.T) {
	c := NewCount(100)
	if _, ok := c.AskLeaving(context.Background(), 10, 91); ok {
		t.Fatal("an ask past the bound with what it leaves was granted")
	}
	held, _ := c.Ask(context.Background(), 50)
	leaving := make(chan *Grant)
	go func() { g, _ := c.AskLeaving(context.Background(), 30, 30); leaving <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return len(c.leaving) == 1 })
	// A plain ask that fits is granted ahead of it.
	ctx, cancel := context.WithTimeout(context.Background(), bounded)
	defer cancel()
	plain, ok := c.Ask(ctx, 20)
	if !ok || c.Held() != 70 {
		t.Fatalf("a plain ask beside a waiting leaving one: %v, holding %d", ok, c.Held())
	}
	plain.Return()
	select {
	case <-leaving:
		t.Fatal("an ask was granted without the room it leaves free beside it")
	default:
	}
	// A plain ask that waits holds back every leaving one, even one that
	// fits.
	big := make(chan *Grant)
	go func() { g, _ := c.Ask(context.Background(), 60); big <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return len(c.queue) == 1 })
	small := make(chan *Grant)
	go func() { g, _ := c.AskLeaving(context.Background(), 1, 1); small <- g }()
	waitFor(t, func() bool { c.mu.Lock(); defer c.mu.Unlock(); return len(c.leaving) == 2 })
	held.Return()
	g60 := granted(t, big)
	select {
	case <-small:
		t.Fatal("a leaving ask was granted while a plain one waited")
	case <-leaving:
		t.Fatal("a leaving ask was granted while a plain one waited")
	default:
	}
	g60.Return()
	g30, g1 := granted(t, leaving), granted(t, small)
	if c.Held() != 31 {
		t.Fatalf("the leaving asks hold %d", c.Held())
	}
	g30.Return()
	g1.Return()
	ended, end := context.WithCancel(context.Background())
	end()
	if g, ok := c.AskLeaving(ended, 10, 10); !ok || g == nil {
		t.Fatal("an ask asked without waiting that fits at once was refused")
	}
}

// granted is the grant an ask waiting on its own goroutine hands back,
// bounded for a loaded host.
func granted(t *testing.T, grants <-chan *Grant) *Grant {
	t.Helper()
	select {
	case g := <-grants:
		return g
	case <-time.After(bounded):
		t.Fatalf("an ask was not granted within %v", bounded)
		return nil
	}
}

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
	for workerauth.SealedBytes(len(`{"v":3,"ok":""}`)+n) > hostapi.MaxAnswerBytes {
		n--
	}
	return strings.Repeat("a", n)
}

// toolCall makes the runner's tool_call through r's relay, and answers its
// answer's status.
func toolCall(r *relayRig) int {
	seq, _ := r.sendCall(call{op: "tool_call", args: map[string]any{"name": "t", "args": map[string]any{}, "guest_fn": "call"}})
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
			count := NewCount(int64(locusroles.Runtime.Memory.Answering))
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
// eighth reads 64 KiB at a time: read-ahead leaves a larger read's piece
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
	ahead := int64(2 * locusroles.Runtime.Memory.FetchReadAheadBytes)
	waitFor(t, func() bool { return r.count.Held() == 7*ahead })
	release()
	for _, re := range refs {
		r.read(re, true)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// A pinned fetch reads ahead with room for its read and the queue behind
// it, and beside them the answers' room and its next piece's, asked without
// waiting and given back at its end; and 64 KiB at a time without that
// room.
func TestAPinnedFetchReadsAheadOnlyWithTheRoomItLeaves(t *testing.T) {
	ahead := int(locusroles.Runtime.Memory.FetchReadAheadBytes)
	big := bytes.Repeat([]byte("r"), 3*ahead)
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(big) })
	room := int64(2*ahead + runnerwire.AnswerRoom + runnerwire.PieceHeld(ahead))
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
				fill += r.count.bound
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
// pinned and attached streams alike: each fetch holds, until its deadline,
// the piece or frame past its credit window, and a pinned one its
// read-ahead beside it; the answer still has its room.
func TestGuestsThatStopReadingLeaveTheLargestHostCallAnswerItsRoom(t *testing.T) {
	host := runtimetest.Start(t)
	count := NewCount(int64(locusroles.Runtime.Memory.Answering))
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
		r    *relayRig
		refs []uint64
	}
	var all []stopped
	for i := range 3 {
		r := fetchRigOn(t, host, count, limits)
		var refs []uint64
		for j := range runnerwire.MaxFetches {
			refs = append(refs, r.attached("call_"+string(rune('a'+i))+string(rune('a'+j)), "GET", "https://api.test/x", nil, nil))
		}
		all = append(all, stopped{r, refs})
	}
	for range 2 {
		r := fetchRigOn(t, host, count, limits)
		var refs []uint64
		for range 8 {
			refs = append(refs, r.fetch(r.pin(up.url("/big"), "fetch", ""), "GET", "/big", nil, nil))
		}
		all = append(all, stopped{r, refs})
	}
	// Every fetch reads its first window, the runner granting nothing back:
	// past it the relay holds what comes next, or waits for its room.
	frameBytes := len(frames[0])
	last := ""
	defer func() {
		if t.Failed() {
			t.Logf("at the last look: %s", last)
		}
	}()
	window := map[bool]int{false: runnerwire.InitialCredit, true: runnerwire.InitialCredit - frameBytes}
	waitFor(t, func() bool {
		settled := 0
		for i, s := range all {
			s.r.drain()
			for _, re := range s.refs {
				if s.r.received(re) >= window[i < 3] {
					settled++
				}
			}
		}
		count.mu.Lock()
		waiting := len(count.queue) + len(count.leaving)
		count.mu.Unlock()
		last = fmt.Sprintf("%d settled, %d waiting, the count holding %d", settled, waiting, count.Held())
		// A fetch that read its window may wait for its next piece's room
		// too, and is counted in both.
		return settled+waiting >= 3*runnerwire.MaxFetches+2*8
	})
	status := toolCall(all[0].r)
	if status != 200 {
		t.Fatalf("the largest answer was answered %d beside guests that stopped reading, the count holding %d", status, count.Held())
	}
	// Every runner reads again at once: one runner's guests that stop
	// reading hold back the others' fetches until they read or end.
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
	up := serveUpstream(t, func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "body") })
	short := func(o *runtimetest.AttemptOptions) { o.Timeout = 2 * time.Second }
	for _, c := range []struct {
		name     string
		left     int64
		attached bool
	}{
		{"a head", 800, false},
		{"a piece", int64(runnerwire.AnswerRoom) + 1000, false},
		{"a frame", int64(runnerwire.AnswerRoom) + 1000, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newFetchRig(t, short)
			r.host.Answer("attached_fetch", runtimetest.Frames([]byte("cframe")))
			pin := r.pin(up.url("/"), "fetch", "")
			full, _ := r.count.Ask(context.Background(), r.count.bound-c.left)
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
	full, _ := r.count.Ask(context.Background(), r.count.bound)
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

// One fetch's worker's abnormal end ends that fetch fetch_failed, what it
// held given back, and its sibling fetch completes.
func TestOneFetchWorkersAbnormalEndEndsItAloneFetchFailed(t *testing.T) {
	up := serveUpstream(t, reached)
	r := newFetchRig(t)
	failing := r.pin(up.url("/one"), "fetch", "")
	sibling := r.pin(up.url("/two"), "fetch", "")
	target := r.end.sent
	workerStarts = func(re uint64) {
		if re == target {
			panic("a fetch worker's failure")
		}
	}
	t.Cleanup(func() { workerStarts = nil })
	one := r.fetch(failing, "GET", "/one", nil, nil)
	two := r.fetch(sibling, "GET", "/two", nil, nil)
	if got := r.read(one, true); got.end != "fetch_failed" {
		t.Fatalf("the failed worker's fetch ended %q", got.end)
	}
	if got := r.read(two, true); got.end != "" || string(got.body) != "reached /two" {
		t.Fatalf("its sibling ended %q", got.end)
	}
	if !r.log.has("a fetch's worker failed") || r.log.has("a fetch worker's failure") {
		t.Fatalf("the log: %v", r.log.all())
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}

// Answers asking together for several times the count are each answered
// once, one after another, as room is given back.
func TestAnswersAskingTogetherForSeveralTimesTheCountAreEachAnswered(t *testing.T) {
	r := newFetchRig(t)
	r.host.Answer("tool_call", runtimetest.Ok(largestAnswer()))
	var seqs []uint64
	for range 4 {
		seq, _ := r.sendCall(call{op: "tool_call", args: map[string]any{"name": "t", "args": map[string]any{}, "guest_fn": "call"}})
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
	full, _ := r.count.Ask(context.Background(), r.count.bound)
	seq, _ := r.sendCall(call{op: "renew"})
	f := r.until("the answer", answerTo(seq))
	full.Return()
	if f.Status != 0 || len(r.host.Requests("renew")) != 1 {
		t.Fatalf("an answer with no room was answered %d", f.Status)
	}
	waitFor(t, func() bool { return r.count.Held() == 0 })
}
