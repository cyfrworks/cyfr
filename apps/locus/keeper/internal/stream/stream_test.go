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
	"os"
	"sync"
	"sync/atomic"
	"testing"
	"testing/synctest"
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
		if n := len(s.open); n != 0 || s.asks != 0 || s.guests != 0 || s.spare != ls.Spare {
			t.Errorf("%d exchanges are open once all were answered, %d and %d guests' somebody is at, and %d is to spare", n, s.asks, s.guests, s.spare)
		}
		s.mu.Unlock()
	}
}

// unread is how much is here that nobody read, and how much room that has.
func (s *Stream) unread() (n, room int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, it := range s.open {
		n, room = n+it.came.Len(), room+it.came.Cap()
	}
	return n, room
}

// As many as guests may have open stand still, some of them once they were
// read on for a while, and others go on, however much they bring. Never is
// more here unread than the connection's credit.
func TestAnExchangeThatTakesNothingKeepsNoOtherWaitingAndTakesNoMoreRoom(t *testing.T) {
	const stalls = ls.MaxExchanges - ls.ReservedExchanges - 1
	_, l := pair(t, func(a *Asked) {
		if a.Op != "attached_fetch" {
			echo(a)
			return
		}
		if a.Begin(200, nil) != nil {
			return
		}
		for a.Write(context.Background(), make([]byte, ls.MaxDataBytes)) == nil {
		}
	}, nil)
	ctx := within(t, time.Minute)
	bounded := func() {
		t.Helper()
		if n, room := l.unread(); n > ls.ConnectionCredit || room > 3*ls.ConnectionCredit {
			t.Fatalf("%d bytes are here unread, in room for %d", n, room)
		}
	}
	var stalled []*Reply
	for i := range stalls {
		r, err := l.Ask(ctx, "attached_fetch", "", []byte("x"))
		if err != nil {
			t.Fatal(err)
		}
		if i < 40 {
			// It is read so far that it may have the most there is.
			if _, err := io.CopyN(io.Discard, r.Body, 4*ls.ExchangeCredit); err != nil {
				t.Fatal(err)
			}
		}
		stalled = append(stalled, r)
		bounded()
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
		bounded()
	}
	// One that is read again goes on.
	if _, err := io.CopyN(io.Discard, stalled[stalls-1].Body, 3*ls.ExchangeCredit); err != nil {
		t.Error(err)
	}
	for _, r := range stalled {
		r.Close()
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.asks != 0 || l.guests != 0 || l.spare != ls.Spare {
		t.Errorf("%d and %d guests' are somebody's still, and %d is to spare", l.asks, l.guests, l.spare)
	}
}

// raw is a Locus's end of a stream whose other end the test writes and reads
// itself.
func raw(t testing.TB, serve func(*Asked)) (*Stream, net.Conn, <-chan error) {
	t.Helper()
	theirs, ours := net.Pipe()
	s := New(ours, Options{Own: ls.Locus, Heard: func() bool { return true }, Serve: serve})
	over := make(chan error, 1)
	go func() { over <- s.Run() }()
	t.Cleanup(func() {
		s.Close()
		_ = theirs.Close()
	})
	return s, theirs, over
}

func opens(t testing.TB, number uint32, bytes uint64) []byte {
	return frame(t, ls.Frame{Exchange: number, Says: &ls.Control{Open: &ls.Open{Op: "start", Bytes: bytes}}})
}

func cancels(t testing.TB, number uint32) []byte {
	return frame(t, ls.Frame{Exchange: number, Says: &ls.Control{Cancel: true}})
}

// However few bytes each frame has, they take the room of their number.
func TestBytesThatComeOneByOneTakeNoMoreRoomThanAtOnce(t *testing.T) {
	s, theirs, _ := raw(t, func(a *Asked) { <-a.Gone() })
	go func() { _, _ = io.Copy(io.Discard, theirs) }()
	_, _ = theirs.Write(opens(t, 1, ls.ExchangeFirst))
	one := frame(t, ls.Frame{Exchange: 1, Data: []byte("x")})
	for range ls.ExchangeFirst {
		if _, err := theirs.Write(one); err != nil {
			t.Fatal(err)
		}
	}
	for ctx := within(t, 10*time.Second); ; time.Sleep(time.Millisecond) {
		n, room := s.unread()
		if n == ls.ExchangeFirst {
			if room > 3*ls.ExchangeFirst {
				t.Errorf("%d bytes have room for %d", n, room)
			}
			return
		}
		if ctx.Err() != nil {
			t.Fatalf("%d bytes came", n)
		}
	}
}

// Whoever asks and waits no more is not somebody less at it here: no more work
// at once than may be open, however fast it is asked for, and the work for each
// is told that nobody waits for it.
func TestNoMoreIsDoneAtOnceThanMayBeOpenHoweverFastItIsLetGoOf(t *testing.T) {
	var at, most, told atomic.Int64
	free := make(chan struct{})
	s, theirs, _ := raw(t, func(a *Asked) {
		n := at.Add(1)
		for m := most.Load(); n > m && !most.CompareAndSwap(m, n); m = most.Load() {
		}
		<-a.Context().Done()
		told.Add(1)
		<-free
		at.Add(-1)
	})
	go func() { _, _ = io.Copy(io.Discard, theirs) }()
	write := func(b []byte) {
		t.Helper()
		if _, err := theirs.Write(b); err != nil {
			t.Fatal(err)
		}
	}
	reaches := func(of *atomic.Int64, n int64) {
		t.Helper()
		for ctx := within(t, 10*time.Second); of.Load() != n; time.Sleep(time.Millisecond) {
			if ctx.Err() != nil {
				t.Fatalf("%d, and not %d", of.Load(), n)
			}
		}
	}
	number := func(n int) uint32 { return uint32(2*n + 1) }
	for n := range ls.MaxExchanges {
		write(opens(t, number(n), 0))
	}
	reaches(&at, ls.MaxExchanges)
	for n := range ls.MaxExchanges {
		write(cancels(t, number(n)))
	}
	reaches(&told, ls.MaxExchanges)
	for n := ls.MaxExchanges; n < 8*ls.MaxExchanges; n++ {
		write(opens(t, number(n), 1))
		write(frame(t, ls.Frame{Exchange: number(n), Data: []byte("x")}))
		write(cancels(t, number(n)))
	}
	write(opens(t, number(8*ls.MaxExchanges), 0))
	// The ping is taken once all before it is.
	write(frame(t, ls.Frame{Says: &ls.Control{Ping: true}}))
	write(frame(t, ls.Frame{Says: &ls.Control{Ping: true}}))
	s.mu.Lock()
	if len(s.waiting) != 1 || len(s.open) != 1 || s.served != ls.MaxExchanges {
		t.Errorf("%d wait and %d are open, with somebody at %d", len(s.waiting), len(s.open), s.served)
	}
	s.mu.Unlock()
	// The one that is waited for has its turn.
	close(free)
	reaches(&at, 1)
	if n := most.Load(); n != ls.MaxExchanges {
		t.Errorf("%d were at work at once", n)
	}
	write(cancels(t, number(8*ls.MaxExchanges)))
	reaches(&at, 0)
}

// One that is there and takes nothing is let go of as soon as more waits to be
// said to it than ever may.
func TestAnEndThatTakesNothingIsLetGoOf(t *testing.T) {
	s, theirs, over := raw(t, func(*Asked) {})
	header := string(bytes.Repeat([]byte("h"), 8_000))
	for range ls.MaxExchanges {
		go func() { _, _ = s.Ask(within(t, 20*time.Second), "renew", header, nil) }()
	}
	select {
	case err := <-over:
		if !errors.Is(err, errBehind) {
			t.Errorf("it is over by %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("the stream goes on")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.said > maxSaid+16_000 || len(s.queue) != 0 {
		t.Errorf("%d bytes were to be said, and %d frames still are", s.said, len(s.queue))
	}
	_ = theirs
}

// A frame is heard when all of it is, and not for as long as it comes; and one
// that is not taken is waited for so long and no longer.
func TestAFrameHasItsTimeEitherWay(t *testing.T) {
	ping := frame(t, ls.Frame{Says: &ls.Control{Ping: true}})
	for name, c := range map[string]struct {
		does func(theirs net.Conn)
		want error
	}{
		"a byte a second": {func(theirs net.Conn) {
			go func() { _, _ = io.Copy(io.Discard, theirs) }()
			for _, b := range ping[:len(ping)-1] {
				_, _ = theirs.Write([]byte{b})
				time.Sleep(time.Second)
			}
		}, errSilent},
		// It says that it is there all along.
		"takes nothing": {func(theirs net.Conn) {
			for range 6 {
				_, _ = theirs.Write(ping)
				time.Sleep(4 * time.Second)
			}
		}, os.ErrDeadlineExceeded},
	} {
		synctest.Test(t, func(t *testing.T) {
			theirs, ours := net.Pipe()
			s := New(ours, Options{Own: ls.Locus, Heard: func() bool { return true }, Serve: func(*Asked) {}})
			over := make(chan error, 1)
			go func() { over <- s.Run() }()
			began := time.Now()
			var does sync.WaitGroup
			does.Go(func() { c.does(theirs) })
			err := <-over
			if took := time.Since(began); !errors.Is(err, c.want) || took > heardWithin+pingEvery+time.Second {
				t.Errorf("%s: it is over after %v by %v", name, took, err)
			}
			_ = theirs.Close()
			does.Wait()
		})
	}
}

// A question that is let go of in the middle of it, or once all of it came, is
// never one that was read whole.
func TestAQuestionNobodyWaitsForIsNotReadShort(t *testing.T) {
	read := make(chan error, 1)
	goes := make(chan struct{})
	_, theirs, _ := raw(t, func(a *Asked) {
		<-goes
		<-a.Gone()
		_, _, err := a.Question(context.Background(), 100)
		read <- err
	})
	go func() { _, _ = io.Copy(io.Discard, theirs) }()
	_, _ = theirs.Write(opens(t, 1, 4))
	_, _ = theirs.Write(frame(t, ls.Frame{Exchange: 1, Data: []byte("whol")}))
	close(goes)
	_, _ = theirs.Write(cancels(t, 1))
	if err := <-read; !errors.Is(err, ErrLost) {
		t.Errorf("it reads as %v", err)
	}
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
	l.asks++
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

// An end lends no more than it says at once, whatever it could spare, and what it
// says may change as it goes.
func TestAnEndLendsNoMoreThanItSays(t *testing.T) {
	const each = 48 << 10
	h, l := pair(t, nil, func(*Asked) {})
	l.mu.Lock()
	most := uint64(each)
	l.o.Lends = func() uint64 { return most }
	l.mu.Unlock()
	h.o.Serve = nil
	lent := func() uint64 {
		l.mu.Lock()
		defer l.mu.Unlock()
		return ls.Spare - l.spare
	}
	l.mu.Lock()
	it := l.newExchange(2)
	l.mu.Unlock()
	for range 10 {
		l.mu.Lock()
		it.window += min(it.window, ls.ExchangeCredit-it.window, l.lends())
		l.spare = ls.Spare - (it.window - ls.ExchangeFirst)
		l.mu.Unlock()
	}
	if n := lent(); n != each {
		t.Errorf("it lent %d of the %d it says", n, each)
	}
	most = 0
	l.mu.Lock()
	defer l.mu.Unlock()
	if n := l.lends(); n != 0 {
		t.Errorf("it would lend %d more than it says", n)
	}
}
