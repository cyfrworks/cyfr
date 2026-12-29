// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"context"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
)

func post(o *Opening, room Room) Posted {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	return o.Post(ctx, "renew", "the-header", []byte("the-body"), room)
}

func reachedBy(t *testing.T, answer func(*stream.Asked)) *Opening {
	t.Helper()
	o := unreached(t, runtimetest.Start(t))
	reach(t, o, answers(answer))
	return o
}

// A call is asked as its callback with its header and its body unchanged,
// and answered with the home's status and bytes; the room is asked once, for
// the length the answer declares.
func TestACallIsAskedOnceAndAnsweredWithTheHomesBytes(t *testing.T) {
	var mu sync.Mutex
	var seen []string
	o := reachedBy(t, func(a *stream.Asked) {
		body, _, _ := a.Question(context.Background(), 100)
		mu.Lock()
		seen = append(seen, a.Op+" "+a.Header+" "+string(body))
		mu.Unlock()
		_ = a.Answer(context.Background(), 200, []byte("sealed answer"))
	})
	var asked []int64
	for range 3 {
		got := post(o, func(n int64) bool { asked = append(asked, n); return true })
		if got.Status != 200 || string(got.Body) != "sealed answer" || got.Unsent {
			t.Fatalf("a call answered %+v", got)
		}
	}
	equal(t, "what the home was asked", seen, []string{"renew the-header the-body", "renew the-header the-body", "renew the-header the-body"})
	if len(asked) != 3 || asked[0] != int64(len("sealed answer")) {
		t.Fatalf("the room was asked %v", asked)
	}
	if got := o.Post(context.Background(), "no_such_callback", "h", nil, nil); !got.Unsent || len(seen) != 3 {
		t.Fatalf("a callback there is not was asked: %+v", got)
	}
}

// A call of a home that has no stream waits for one, and is unsent where its
// context, or the opening, ends first: nothing of it happened.
func TestACallWaitsForAStreamAndIsUnsentWithoutOne(t *testing.T) {
	o := unreached(t, runtimetest.Start(t))
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if got := o.Post(ctx, "renew", "h", nil, nil); !got.Unsent || got.Status != 0 {
		t.Fatalf("a call without a stream answered %+v", got)
	}
	came := make(chan Posted, 1)
	go func() { came <- post(o, nil) }()
	ok := answers(func(a *stream.Asked) { _ = a.Answer(context.Background(), 200, nil) })
	time.Sleep(20 * time.Millisecond) // sleep-ok: the call is made to wait first
	reach(t, o, ok)
	if got := <-came; got.Status != 200 {
		t.Fatalf("a call that waited for its stream answered %+v", got)
	}
	// The stream it had is over: the next call waits for the next one.
	o.mu.Lock()
	s := o.live
	o.mu.Unlock()
	s.Close()
	go func() { came <- post(o, nil) }()
	time.Sleep(20 * time.Millisecond) // sleep-ok: the call is made to wait first
	reach(t, o, ok)
	if got := <-came; got.Status != 200 {
		t.Fatalf("a call after its stream was over answered %+v", got)
	}
	ended := unreached(t, runtimetest.Start(t))
	go func() { came <- post(ended, nil) }()
	ended.close()
	if got := <-came; !got.Unsent {
		t.Fatalf("a call whose opening ended answered %+v", got)
	}
}

// A call that was sent and met no answer is lost, never unsent: its effect
// may have happened. So is one the home says nobody can say of, and one
// whose stream ends under it.
func TestACallSentAndUnansweredIsLostNotUnsent(t *testing.T) {
	for why, answer := range map[string]func(o *Opening) func(*stream.Asked){
		"no answer in time":  func(*Opening) func(*stream.Asked) { return func(a *stream.Asked) { <-a.Gone() } },
		"nobody can say":     func(*Opening) func(*stream.Asked) { return func(*stream.Asked) {} },
		"its stream is over": func(o *Opening) func(*stream.Asked) { return func(*stream.Asked) { o.attach(nil) } },
	} {
		o := unreached(t, runtimetest.Start(t))
		reach(t, o, answers(answer(o)))
		ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
		if got := o.Post(ctx, "tool_call", "h", []byte("b"), nil); got.Unsent || got.Status != 0 {
			t.Errorf("%s: a call sent and unanswered answered %+v", why, got)
		}
		cancel()
	}
}

// An answer past the bound, or one the count has no room for, is one that
// did not arrive when it is a 200; a refusal keeps its status and none of
// its body.
func TestAnAnswerPastTheBoundOrWithoutRoomDidNotArriveButARefusalKeepsItsStatus(t *testing.T) {
	big := bytes.Repeat([]byte("a"), hostapi.MaxAnswerBytes+1)
	for _, c := range []struct {
		status int
		body   []byte
		room   bool
		want   Posted
	}{
		{200, big, true, Posted{}},
		{413, big, true, Posted{Status: 413}},
		{200, []byte("fits"), false, Posted{}},
		{503, []byte("refusal"), false, Posted{Status: 503}},
		{200, big[1:], true, Posted{Status: 200, Body: big[1:]}},
	} {
		o := reachedBy(t, func(a *stream.Asked) { _ = a.Answer(context.Background(), c.status, c.body) })
		got := post(o, func(int64) bool { return c.room })
		if got.Status != c.want.Status || !bytes.Equal(got.Body, c.want.Body) || got.Unsent {
			t.Errorf("a %d of %d bytes, room %v: %d, %d bytes", c.status, len(c.body), c.room, got.Status, len(got.Body))
		}
	}
}

// A refusal whose body is cut short of the length it declares, or is still
// being read at the call's deadline, did not arrive: it is answered with no
// status, as a lost answer, never with its status.
func TestARefusalWhoseBodyIsCutShortOrNotReadByItsDeadlineIsLost(t *testing.T) {
	for _, status := range []int{413, 503} {
		for _, body := range []string{"0123456789", ""} {
			o := reachedBy(t, func(a *stream.Asked) {
				if a.Begin(status, locusstream.Counted(100)) == nil && body != "" {
					_ = a.Write(context.Background(), []byte(body))
				}
			})
			if got := post(o, func(int64) bool { return true }); got.Status != 0 || got.Unsent || len(got.Body) != 0 {
				t.Errorf("a %d cut short at %d bytes answered %+v", status, len(body), got)
			}
		}
	}
	o := reachedBy(t, func(a *stream.Asked) {
		_ = a.Begin(413, locusstream.Counted(100))
		_ = a.Write(context.Background(), []byte("0123"))
		<-a.Gone()
	})
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	if got := o.Post(ctx, "renew", "h", []byte("b"), nil); got.Status != 0 || got.Unsent {
		t.Errorf("a 413 still read at its deadline answered %+v", got)
	}
}

// An answer with no body asks the count for nothing; one that declares no
// length asks for the answer bound.
func TestAnAnswerAsksTheCountForWhatItDeclaresOrTheBound(t *testing.T) {
	asked := 0
	empty := reachedBy(t, func(a *stream.Asked) { _ = a.Answer(context.Background(), 200, nil) })
	if got := post(empty, func(int64) bool { asked++; return true }); got.Status != 200 || asked != 0 {
		t.Fatalf("an empty answer: %+v, the room asked %d times", got, asked)
	}
	open := reachedBy(t, func(a *stream.Asked) {
		_ = a.Begin(200, nil)
		_ = a.Write(context.Background(), []byte("part"))
		_ = a.Write(context.Background(), []byte("s"))
		_ = a.End()
	})
	var room int64
	if got := post(open, func(n int64) bool { room = n; return true }); string(got.Body) != "parts" || room != hostapi.MaxAnswerBytes {
		t.Fatalf("an answer of no declared length asked %d: %+v", room, got)
	}
}

// An opening ends once its home was silent for endsAfter on a clock that
// goes on while the machine sleeps, and is not heard again after.
func TestAnOpeningIsNotHeardAgainOnceItWasSilentForTooLong(t *testing.T) {
	host := runtimetest.Start(t)
	now := time.Hour
	o := NewOpening(context.Background(), host.Home, host.Of(), host.Key(testService).Worker(), func() time.Duration { return now })
	defer o.close()
	now += endsAfter - 1
	if !o.hears() || o.silentFor() != 0 {
		t.Fatal("a home heard in time is silent")
	}
	now += endsAfter
	if o.hears() || o.silentFor() != endsAfter {
		t.Fatal("a home silent for too long is heard")
	}
	if first := homekeys.SinceStart(); homekeys.SinceStart() < first {
		t.Fatal("the machine's time goes back")
	}
}

func TestAnIdIsItsHomesWhereItNamesItFirst(t *testing.T) {
	host := runtimetest.Start(t)
	o := unreached(t, host)
	for id, want := range map[string]bool{
		host.ID("run_1"): true, host.ID("a/b"): true, host.ID(""): false, host.Home: false, "run_1": false, "": false,
		runtimetest.Start(t).ID("run_1"): false, host.Home + "x/run_1": false, "x" + host.ID("run_1"): false,
	} {
		if o.owns(id) != want {
			t.Errorf("%q is the home's: %v", id, !want)
		}
	}
}
