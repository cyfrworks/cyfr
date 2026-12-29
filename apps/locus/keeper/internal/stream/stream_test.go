// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package stream

import (
	"bytes"
	"context"
	"errors"
	"io"
	"math/rand/v2"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	ls "github.com/cyfr/locus/keeper/internal/wire/locusstream"
)

// pair is a home's and a Locus's end of one stream over loopback, each
// answering with what is given, or cancelling where it is nil. Both are over
// as t ends.
func pair(t testing.TB, home, locus func(*Asked)) (h, l *Stream) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	dialled, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	accepted, err := ln.Accept()
	if err != nil {
		t.Fatal(err)
	}
	heard := func() bool { return true }
	none := func(*Asked) {}
	if home == nil {
		home = none
	}
	if locus == nil {
		locus = none
	}
	h = New(dialled, Options{Own: ls.Home, Heard: heard, Serve: home})
	l = New(accepted, Options{Own: ls.Locus, Heard: heard, Serve: locus})
	var runs sync.WaitGroup
	runs.Go(func() { _ = h.Run() })
	runs.Go(func() { _ = l.Run() })
	t.Cleanup(func() {
		h.Close()
		l.Close()
		runs.Wait()
	})
	return h, l
}

func within(t testing.TB, d time.Duration) context.Context {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	t.Cleanup(cancel)
	return ctx
}

func text(n int, seed uint64) []byte {
	b := make([]byte, n)
	r := rand.New(rand.NewPCG(seed, 7))
	for i := range b {
		b[i] = byte(r.Uint32())
	}
	return b
}

// echo answers a question with itself: whole, or in pieces until its end
// where it is asked to.
func echo(a *Asked) {
	ctx := context.Background()
	b, _, err := a.Question(ctx, 1<<30)
	if err != nil {
		return
	}
	if a.Op != "attached_fetch" {
		_ = a.Answer(ctx, 200, b)
		return
	}
	if a.Begin(200, nil) != nil {
		return
	}
	for len(b) > 0 {
		n := min(len(b), 50_001)
		if a.Write(ctx, b[:n]) != nil {
			return
		}
		b = b[n:]
	}
	_ = a.End()
}

func TestEachEndIsAnsweredWhatItAskedHoweverMuchIsAskedAtOnce(t *testing.T) {
	h, l := pair(t, echo, echo)
	ctx := within(t, time.Minute)
	var asks sync.WaitGroup
	for i := range 160 {
		asks.Go(func() {
			s, op := h, "start"
			if i%2 == 1 {
				s, op = l, []string{"renew", "storage", "attached_fetch"}[i%3]
			}
			for round := range 3 {
				b := text([]int{0, 1, 4_000, ls.MaxDataBytes, 300_000, 900_000}[(i+round)%6], uint64(i))
				r, err := s.Ask(ctx, op, "", b)
				if err != nil {
					t.Errorf("%s %d: %v", op, i, err)
					return
				}
				if (r.Bytes == nil) != (op == "attached_fetch") {
					t.Errorf("%s says how long its answer is: %v", op, r.Bytes)
				}
				if got, err := io.ReadAll(r.Body); err != nil || r.Status != 200 || !bytes.Equal(got, b) {
					t.Errorf("%s %d: %d bytes of %d (%v)", op, i, len(got), len(b), err)
				}
				r.Close()
			}
		})
	}
	asks.Wait()
	for _, s := range []*Stream{h, l} {
		s.mu.Lock()
		if n := len(s.open); n != 0 || s.guests != 0 {
			t.Errorf("%d exchanges and %d guests' are open once all were answered", n, s.guests)
		}
		s.mu.Unlock()
	}
}

// What is answered to somebody who reads none of it fills its exchange's
// credit and waits there, while others go on, more of them than the
// connection's whole credit is worth.
func TestAnExchangeThatTakesNothingKeepsNoOtherWaiting(t *testing.T) {
	const stalls = 20
	var written atomic.Int64
	full := make(chan struct{})
	h, l := pair(t, func(a *Asked) {
		if a.Op != "attached_fetch" {
			echo(a)
			return
		}
		if a.Begin(200, nil) != nil {
			return
		}
		for a.Write(context.Background(), make([]byte, ls.MaxDataBytes)) == nil {
			if written.Add(ls.MaxDataBytes) == stalls*ls.ExchangeCredit {
				close(full)
			}
		}
	}, nil)
	ctx := within(t, time.Minute)
	var stalled []*Reply
	for range stalls {
		r, err := l.Ask(ctx, "attached_fetch", "", []byte("x"))
		if err != nil {
			t.Fatal(err)
		}
		stalled = append(stalled, r)
	}
	select {
	case <-full:
	case <-ctx.Done():
		t.Fatalf("%d bytes were written, not all that %d exchanges may hold", written.Load(), stalls)
	}
	for i := range 40 {
		b := text(300_000, uint64(i))
		r, err := l.Ask(ctx, "storage", "h", b)
		if err != nil {
			t.Fatal(err)
		}
		if got, err := io.ReadAll(r.Body); err != nil || !bytes.Equal(got, b) {
			t.Fatalf("%d bytes of %d (%v)", len(got), len(b), err)
		}
	}
	if n := written.Load(); n != stalls*ls.ExchangeCredit {
		t.Errorf("%d bytes were written to who reads nothing", n)
	}
	// One that is read again goes on.
	if _, err := io.CopyN(io.Discard, stalled[0].Body, 3*ls.ExchangeCredit); err != nil {
		t.Error(err)
	}
	for _, r := range stalled {
		r.Close()
	}
	_ = h
}

func TestWhoWaitsNoMoreIsToldToTheOther(t *testing.T) {
	gone := make(chan struct{})
	_, l := pair(t, func(a *Asked) {
		<-a.Gone()
		if err := a.Answer(context.Background(), 200, []byte("late")); !errors.Is(err, ErrOver) {
			t.Errorf("an answer nobody waits for: %v", err)
		}
		close(gone)
	}, nil)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		_, err := l.Ask(ctx, "tool_call", "h", []byte("x"))
		done <- err
	}()
	time.Sleep(20 * time.Millisecond)
	cancel()
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Errorf("who waits no more: %v", err)
	}
	select {
	case <-gone:
	case <-within(t, 10*time.Second).Done():
		t.Fatal("the other end was not told")
	}
}

func TestWhatNobodyCanSayIsLost(t *testing.T) {
	asked := make(chan struct{}, 8)
	h, l := pair(t, func(a *Asked) {
		asked <- struct{}{}
		switch a.Op {
		case "storage": // Says nothing at all.
		case "attached_fetch": // Breaks off.
			_ = a.Begin(200, nil)
			_ = a.Write(context.Background(), []byte("half"))
		default:
			<-a.Gone()
		}
	}, nil)
	ctx := within(t, 20*time.Second)
	if _, err := l.Ask(ctx, "storage", "h", []byte("x")); !errors.Is(err, ErrLost) {
		t.Errorf("an exchange that is left: %v", err)
	}
	r, err := l.Ask(ctx, "attached_fetch", "h", nil)
	if err != nil {
		t.Fatal(err)
	}
	if got, err := io.ReadAll(r.Body); !errors.Is(err, ErrLost) || string(got) != "half" {
		t.Errorf("an answer that breaks off reads %q, %v", got, err)
	}
	<-asked
	<-asked
	done := make(chan error, 1)
	go func() {
		_, err := l.Ask(ctx, "renew", "h", nil)
		done <- err
	}()
	<-asked
	h.Close()
	if err := <-done; !errors.Is(err, ErrLost) {
		t.Errorf("an exchange whose stream ends: %v", err)
	}
	<-l.Over()
	if _, err := l.Ask(ctx, "renew", "h", nil); !errors.Is(err, ErrUnsent) {
		t.Errorf("an exchange on a stream that is over: %v", err)
	}
}

// Guests' exchanges are held back before the last of Locus's, which are for
// what runs are held by; one more waits for its turn, and a home's are all
// alike.
func TestGuestsLeaveTheReservedExchangesFree(t *testing.T) {
	free := make(chan struct{})
	var held atomic.Int64
	_, l := pair(t, func(a *Asked) {
		held.Add(1)
		select {
		case <-free:
			_ = a.Answer(context.Background(), 200, nil)
		case <-a.Gone():
		}
	}, nil)
	ctx := within(t, 30*time.Second)
	var asks sync.WaitGroup
	const guests = ls.MaxExchanges - ls.ReservedExchanges
	for range guests {
		asks.Go(func() {
			if _, err := l.Ask(ctx, "question_wait", "h", nil); err != nil {
				t.Error(err)
			}
		})
	}
	for held.Load() < guests {
		time.Sleep(time.Millisecond)
	}
	short, cancel := context.WithTimeout(ctx, 50*time.Millisecond)
	defer cancel()
	if _, err := l.Ask(short, "storage", "h", nil); !errors.Is(err, ErrUnsent) {
		t.Errorf("a guest's past the last of theirs: %v", err)
	}
	for range ls.ReservedExchanges {
		asks.Go(func() {
			if _, err := l.Ask(ctx, "renew", "h", nil); err != nil {
				t.Error(err)
			}
		})
	}
	for held.Load() < ls.MaxExchanges {
		time.Sleep(time.Millisecond)
	}
	asks.Go(func() {
		if _, err := l.Ask(ctx, "storage", "h", nil); err != nil {
			t.Errorf("a guest's that waited its turn: %v", err)
		}
	})
	close(free)
	asks.Wait()
}

func TestAQuestionPastItsBoundIsAnsweredUnread(t *testing.T) {
	h, _ := pair(t, nil, func(a *Asked) {
		if _, fits, err := a.Question(context.Background(), 1000); fits || err != nil {
			t.Errorf("a question past its bound: %v, %v", fits, err)
		}
		_ = a.Answer(context.Background(), 413, []byte("too long"))
	})
	ctx := within(t, 20*time.Second)
	for range 5 {
		r, err := h.Ask(ctx, "start", "", make([]byte, 700_000))
		if err != nil {
			t.Fatal(err)
		}
		if got, err := io.ReadAll(r.Body); err != nil || r.Status != 413 || string(got) != "too long" {
			t.Errorf("%d %q, %v", r.Status, got, err)
		}
	}
}

// An end that breaks the rules, or is silent for too long, is hung up on.
func TestAStreamIsOverAtTheFirstFrameThatHasNoPlace(t *testing.T) {
	for name, c := range map[string]struct {
		bytes []byte
		heard bool
		want  error
	}{
		"no frame":             {[]byte("GET / HTTP/1.1\r\n\r\n"), true, ls.ErrUnknownKind},
		"an answer to nothing": {frame(t, ls.Frame{Exchange: 2, Says: &ls.Control{Answer: &ls.Answer{Status: 200}}}), true, ls.ErrOutOfOrder},
		"silent for too long":  {frame(t, ls.Frame{Says: &ls.Control{Ping: true}}), false, errSilent},
	} {
		theirs, ours := net.Pipe()
		s := New(ours, Options{Own: ls.Locus, Heard: func() bool { return c.heard }, Serve: func(*Asked) {}})
		done := make(chan error, 1)
		go func() { done <- s.Run() }()
		_, _ = theirs.Write(c.bytes)
		select {
		case err := <-done:
			if !errors.Is(err, c.want) {
				t.Errorf("%s: %v", name, err)
			}
		case <-time.After(10 * time.Second):
			t.Fatalf("%s: the stream goes on", name)
		}
		_ = theirs.Close()
	}
}

func frame(t testing.TB, f ls.Frame) []byte {
	t.Helper()
	b, err := f.Write()
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// An end that has opened its last exchange ends the stream, so that another
// begins at the first.
func TestAStreamEndsWithItsNumbers(t *testing.T) {
	h, l := pair(t, echo, nil)
	last := ^uint32(0) - 1
	open := ls.Frame{Exchange: last, Says: &ls.Control{Open: &ls.Open{Op: "renew"}}}
	l.mu.Lock()
	it := l.newExchange(last)
	it.own = true
	l.open[last] = it
	err := l.put(open, nil)
	l.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	ctx := within(t, 10*time.Second)
	if _, err := l.Ask(ctx, "renew", "", nil); !errors.Is(err, ErrUnsent) {
		t.Errorf("one past the last: %v", err)
	}
	<-h.Over()
}
