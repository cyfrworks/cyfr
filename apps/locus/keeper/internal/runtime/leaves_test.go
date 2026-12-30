// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/http"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// empties is whether the room is whole again within a while.
func (a *asks) empties() bool {
	for until := time.Now().Add(20 * time.Second); time.Now().Before(until); time.Sleep(5 * time.Millisecond) { // sleep-ok: polled
		if a.count.Held() == 0 {
			return true
		}
	}
	return false
}

// Room that came with a relay's end, behind it or while it closes, is given back.
func TestRoomThatCameWithARelaysEndIsGivenBack(t *testing.T) {
	for what, last := range map[string]relayIn{"stopped": {stop: true}, "its runner gone": {ended: true}, "a write failed": {failed: true}} {
		a := newAsks()
		r := &relay{in: newMailbox[relayIn](), done: make(chan struct{})}
		s := &relayState{r: r, p: RelayParams{Runner: "r", Log: &testLog{}}, flushed: make(chan struct{}), out: newMailbox[outgoing]()}
		r.in.Put(last)
		for range 3 {
			room, ok := a.take(context.Background(), "home", 1000, nil)
			if !ok {
				t.Fatal("no room")
			}
			r.in.Put(relayIn{room: room})
		}
		close(s.flushed)
		s.run(func() {}, func() {})
		if held := a.count.Held(); held != 0 {
			t.Errorf("%s: %d bytes are held of nothing", what, held)
		}
	}
	a := newAsks()
	room, _ := a.take(context.Background(), "home", 1000, nil)
	s := &relayState{r: &relay{in: newMailbox[relayIn]()}, p: RelayParams{Log: &testLog{}}, flushed: make(chan struct{}), out: newMailbox[outgoing]()}
	s.r.in.Put(relayIn{room: room})
	s.r.in.Put(relayIn{stop: true})
	s.flush()
	if held := a.count.Held(); held != 0 {
		t.Errorf("room that came as a relay closed: %d bytes are held of nothing", held)
	}
}

// farNames has what admits a child span more than every call may keep.
func farNames(o *runtimetest.AttemptOptions) {
	domains := make([]any, 400)
	for i := range domains {
		domains[i] = fmt.Sprintf("a-host-of-a-long-name-%d.test", i)
	}
	o.Egress = map[string]any{"domains": domains, "methods": []any{"GET"}, "schemes": []any{"https"}, "private_ips": []any{}}
}

// However and whenever a runner ends, what it asked holds nothing after it: calls its home
// does not take, a request its server does not, and an admission that comes no further.
func TestARunnersEndGivesBackAllItsRoom(t *testing.T) {
	shared := service
	service = NewShared()
	defer func() { service = shared }()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close() // it takes no connection, and none of a request
	url := "http://api.test:" + strconv.Itoa(ln.Addr().(*net.TCPAddr).Port) + "/x"
	never := make(chan struct{})
	defer close(never)
	host := runtimetest.Start(t)
	held := false
	for range 40 {
		r := fetchRigOn(t, host)
		_, child := r.childOf("far", farNames)
		r.host.Answer("admit_child", runtimetest.Midway(never, child))
		pin := r.pin(url, "fetch", "")
		r.admits("ck_far")
		r.fetch(pin, "POST", "/x", nil, bytes.Repeat([]byte("b"), 1<<20))
		r.toolCall()
		time.Sleep(time.Duration(rand.IntN(8000)) * time.Microsecond) // sleep-ok: when it ends is any moment
		held = held || service.asks.count.Held() > 0
		if rand.IntN(2) == 0 {
			r.relay.stop()
		} else {
			r.relay.ended()
		}
		<-r.relay.done
	}
	if !held || !service.asks.empties() {
		t.Fatalf("held before: %v; %d bytes are held of runners that are gone", held, service.asks.count.Held())
	}
}

// A child whose long document its home sends no more of holds up no other child of its
// runner.
func TestAnAdmissionThatStandsStillHoldsUpNoOther(t *testing.T) {
	r := newRelayRig(t)
	never := make(chan struct{})
	defer close(never)
	began := time.Now()
	for n := range 4 {
		_, child := r.childOf("still "+strconv.Itoa(n), farNames)
		r.host.Answer("admit_child", runtimetest.Midway(never, child))
		first, came := r.admits("ck_still_"+strconv.Itoa(n)), 0
		for came <= pinAnswer {
			f := r.until("some of an admission", answerTo(first))
			if came += len(f.Body); f.Left == 0 || strings.Contains(string(f.Body), ".") {
				t.Fatal("all of what admits it came")
			}
		}
	}
	next, answer := r.childOf("goes on", farNames)
	r.host.Answer("admit_child", answer)
	if got := r.answered(r.admits("ck_goes_on")); got.status != 200 || time.Since(began) > standsStill/2 {
		t.Fatalf("beside four that stand still a child's admission was answered %d after %v", got.status, time.Since(began))
	}
	r.runs(next)
}

// A runner that stops taking what it is handed keeps none of its home's room for what
// admits its child: a document that was read has none, and one that is still to come gives
// way to what waits. It has one piece still, and nothing behind it.
func TestARunnerThatTakesNothingKeepsNoRoomOfAnAdmission(t *testing.T) {
	shared := service
	defer func() { service = shared }()
	never := make(chan struct{})
	defer close(never)
	for what, whole := range map[string]bool{"all of it came": true, "some of it came": false} {
		service = NewShared()
		service.asks.still = 200 * time.Millisecond
		r := newRelayRig(t)
		_, child := r.childOf("far", farNames)
		if !whole {
			child = runtimetest.Midway(never, child)
		}
		r.host.Answer("admit_child", child)
		held, release := r.end.holdWrite(1)
		seq := r.admits("ck_far")
		// It takes what comes until the document is long, or has come whole.
		taken, writes := 0, 0
		for {
			var piece struct{ Body []byte }
			if err := json.Unmarshal((<-held)[4:], &piece); err != nil {
				t.Fatal(err)
			}
			if taken += len(piece.Body); whole && bytes.IndexByte(piece.Body, '.') >= 0 || !whole && taken > pinAnswer {
				break
			}
			writes++
			next := release
			held, release = r.end.holdWrite(1)
			next()
		}
		if has := service.asks.count.Held(); (has == 0) != whole {
			t.Errorf("%s: %d bytes are held", what, has)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		room, ok := service.asks.take(ctx, r.host.Home, service.asks.share, nil)
		cancel()
		if !ok {
			t.Errorf("%s: its home finds no room", what)
		}
		room.gone()
		if has := service.asks.count.Held(); has != 0 {
			t.Errorf("%s: %d bytes are held of a document that is over", what, has)
		}
		if n := len(r.end.frames()); n != writes {
			t.Errorf("%s: %d frames were written beside the one it does not take", what, n)
		}
		release()
		if got := r.answered(seq); (got.pieces > 0) != whole {
			t.Errorf("%s: the rest came as %+v once its runner took it", what, got)
		}
	}
}

// An attached answer that breaks off within a frame is told at once, though its runner
// grants nothing back of a frame that is not whole.
func TestAnAttachedAnswerThatBreaksOffWithinAFrameEndsAtOnce(t *testing.T) {
	host := runtimetest.Start(t)
	r := fetchRigOn(t, host)
	reach(t, openingOf(t, host), answers(func(a *stream.Asked) {
		_ = a.Begin(200, nil)
		_ = a.Write(context.Background(), []byte{0, 0, 0, 6, 'c', 'a'})
	}))
	began := time.Now()
	re := r.attached("call_cut", "GET", "https://api.test/x", nil, nil)
	if f := r.until("some of a frame", func(f runnerwire.Frame) bool { return f.Re == re && f.Kind == runnerwire.KindAttachedFrame }); f.Left != 4 {
		t.Fatalf("%d bytes are left of it", f.Left)
	}
	end := r.until("the fetch's end", func(f runnerwire.Frame) bool { return f.Re == re && f.Kind == runnerwire.KindFetchEnd })
	if end.Error == "" || end.Error == "timeout" || time.Since(began) > 5*time.Second {
		t.Fatalf("it ended %q after %v", end.Error, time.Since(began))
	}
}

// An answer's head is bounded by what it holds once it is read, however it comes: what a
// server sends of small headers is refused before it is all there, and what a common one
// sends is not. Those of interim answers are counted with it.
func TestAnAnswersHeadIsBoundedByWhatItHolds(t *testing.T) {
	small := func(n int) string {
		var b strings.Builder
		for i := range n {
			fmt.Fprintf(&b, "x-%d: v\r\n", i)
		}
		return b.String()
	}
	const end = "content-length: 2\r\n\r\nok"
	for what, c := range map[string]struct {
		head string
		end  string
	}{
		"a common one":       {"HTTP/1.1 200 OK\r\n" + small(60) + "x-long: " + strings.Repeat("a", 7000) + "\r\n" + end, ""},
		"many small":         {"HTTP/1.1 200 OK\r\n" + small(260), "response_headers_too_large"},
		"interim ones":       {strings.Repeat("HTTP/1.1  103 Early Hints\r\n"+small(20)+"\r\n", 3) + "HTTP/1.1 200 OK\r\n" + small(100) + end, ""},
		"a long interim one": {"HTTP/1.1 103 Early Hints\r\n" + small(260), "response_headers_too_large"},
		"after interim ones": {"HTTP/1.1 103 Early Hints\r\n\r\nHTTP/1.1  103\r\n\r\nHTTP/1.1 200 OK\r\n" + small(260), "response_headers_too_large"},
		"interim for ever":   {strings.Repeat("HTTP/1.1 103 Early Hints\r\nlink: a\r\n\r\n", 200), "response_headers_too_large"},
		"lines in its body":  {"HTTP/1.1 200 OK\r\ncontent-length: 4000\r\n\r\n" + strings.Repeat("\n", 4000), ""},
	} {
		t.Run(what, func(t *testing.T) {
			stay := make(chan struct{})
			defer close(stay)
			port := peer(t, func(conn net.Conn) {
				_, _ = http.ReadRequest(bufio.NewReader(conn))
				_, _ = io.WriteString(conn, c.head)
				<-stay
			})
			r := newFetchRig(t)
			pin := r.pin("http://api.test:"+strconv.Itoa(port)+"/", "fetch", "")
			if got := r.read(r.fetch(pin, "GET", "/", nil, nil), true); got.end != c.end {
				t.Fatalf("ended %q, not %q", got.end, c.end)
			}
		})
	}
}

// What admits a child keeps none of its home's room once that is wanted, and is there to be
// read still where all of it had come: its runner has the answer beside it.
func TestADocumentThatGivesWayAsItCameWholeIsReadStill(t *testing.T) {
	a := roomOf(1<<20, 1<<20, time.Hour)
	for text, want := range map[string]string{"admits.answer": "admits", "adm": ""} {
		r := &reading{half: workerauth.Admits}
		room, _ := a.take(t.Context(), "a", admitsHold, nil)
		r.has(room)
		r.take([]byte(text), 9)
		whole := r.gives()
		if held := a.count.Held(); held != 0 || whole != (want != "") || string(r.whole()) != want {
			t.Errorf("of %q %d bytes are held, whole %t", text, held, whole)
		}
		r.over()
	}
}
