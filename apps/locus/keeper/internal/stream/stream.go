// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package stream runs one end of the stream between a home and the runtime
// of its Locus over a connection: how the two make the connection and greet
// one another (greet.go), and the exchanges either opens on it once the hello
// is welcomed (Stream). Package locusstream has the frames and the rules
// each end is held to.
package stream

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"

	ls "github.com/cyfr/locus/keeper/internal/wire/locusstream"
)

const (
	pingEvery = ls.PingEveryMs * time.Millisecond
	// writtenWithin is how long the other end may take to take one frame
	// before the stream is over: it is as good as silent.
	writtenWithin = ls.EndsAfterMs * time.Millisecond
	// creditAfter and connectionCreditAfter are how much is taken before it
	// is given back, in one exchange and in all: a part of the credit, so
	// that whoever sends never waits for what was already taken.
	creditAfter           = ls.ExchangeCredit / 4
	connectionCreditAfter = ls.ConnectionCredit / 8
)

var (
	// ErrUnsent is an exchange of which nothing was sent: the stream was
	// over, or no exchange was free before its context ended.
	ErrUnsent = errors.New("stream: nothing was sent")
	// ErrLost is an exchange whose other end cannot say what became of it,
	// or whose stream ended before it did.
	ErrLost = errors.New("stream: the exchange is lost")
	// ErrClosed is a stream that this end closed.
	ErrClosed = errors.New("stream: closed")
	// ErrOver is an exchange that is over, so nothing more of it is sent.
	ErrOver = errors.New("stream: the exchange is over")
	// errSilent is a stream whose other end was not heard in time.
	errSilent = errors.New("stream: nothing is heard")
	// errNumbers is a stream on which this end has no exchange left.
	errNumbers = errors.New("stream: every exchange was opened")
)

// Options are what a stream runs with.
type Options struct {
	// Own is which end this is.
	Own ls.End
	// Heard is told of each frame of the other end's as it comes, and
	// whether the stream goes on: false, it had been silent for too long.
	Heard func() bool
	// Serve answers what the other end asks, each on a goroutine of its own.
	// What it leaves unanswered is cancelled as it returns.
	Serve func(*Asked)
}

// Stream is one end of a stream whose hello was welcomed. Every exchange
// has its own credit in both directions: one that takes nothing keeps no
// other waiting, since what comes is taken off the connection at once,
// whoever it is for.
//
// One goroutine reads the connection and one writes it, each frame in the
// order it was put (put), which is the order the ledger wrote it down in.
type Stream struct {
	o    Options
	conn net.Conn
	over chan struct{}

	mu     sync.Mutex
	why    error // set once, before over closes
	ledger *ls.Ledger
	// open are the exchanges that are open, and guests how many of this
	// end's own are none of the reserved.
	open   map[uint32]*exchange
	guests int
	// taken is what came in all exchanges and was not given back.
	taken uint64
	queue []queued
	// wake says that the queue has something; turn is closed, and another
	// made, as an exchange of this end's ends.
	wake chan struct{}
	turn chan struct{}
}

type queued struct {
	bytes   []byte
	written chan struct{} // nil where nobody waits for it
}

// exchange is one that is open here, or whose last bytes are still to be
// read here. The stream's mutex holds it.
type exchange struct {
	number uint32
	own    bool
	guest  bool
	// came is what came and was not read, whole that nothing more comes,
	// and lost that nobody can say.
	came  [][]byte
	whole bool
	lost  bool
	// taken is what was read and not given back.
	taken  uint64
	answer *ls.Answer
	// news says that one of the above changed, and more that this end may
	// send more.
	news chan struct{}
	more chan struct{}
	// gone closes once the exchange is over, whoever ended it.
	gone chan struct{}
}

func signal(c chan struct{}) {
	select {
	case c <- struct{}{}:
	default:
	}
}

// New is one end of the stream over conn, whose hello was welcomed. Run runs
// it.
func New(conn net.Conn, o Options) *Stream {
	return &Stream{o: o, conn: conn, over: make(chan struct{}), ledger: ls.NewLedger(o.Own), open: map[uint32]*exchange{},
		wake: make(chan struct{}, 1), turn: make(chan struct{})}
}

// Over closes once the stream is over.
func (s *Stream) Over() <-chan struct{} { return s.over }

// Run runs the stream until it is over, and answers why.
func (s *Stream) Run() error {
	var writer sync.WaitGroup
	writer.Go(s.write)
	err := s.read()
	s.end(err)
	writer.Wait()
	return s.why
}

// Close ends the stream: every exchange open on it is lost.
func (s *Stream) Close() { s.end(ErrClosed) }

func (s *Stream) end(why error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.why != nil {
		return
	}
	s.why = why
	close(s.over)
	_ = s.conn.Close()
	for _, it := range s.open {
		it.lost = !it.whole
		close(it.gone)
		signal(it.news)
	}
	clear(s.open)
	s.queue = nil
}

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

func (s *Stream) read() error {
	r := bufio.NewReaderSize(s.conn, 64<<10)
	for {
		f, err := ReadFrame(r)
		if err != nil {
			return err
		}
		if !s.o.Heard() {
			return errSilent
		}
		if err := s.take(f); err != nil {
			return fmt.Errorf("stream: the other end's %v: %w", f, err)
		}
	}
}

// take takes one frame of the other end's. It never waits: what the frame
// brings is kept for whoever its exchange is of.
func (s *Stream) take(f ls.Frame) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.why != nil {
		return s.why
	}
	it := s.open[f.Exchange]
	took, err := s.ledger.Takes(f)
	if err != nil {
		return err
	}
	if n := len(f.Data); n > 0 {
		s.taken += uint64(n)
		if s.taken >= connectionCreditAfter {
			s.say(0, &ls.Control{Credit: &s.taken})
			s.taken = 0
		}
	}
	switch says := f.Says; {
	case says != nil && says.Open != nil:
		s.asked(f.Exchange, *says.Open, took.Whole)
		return nil
	case says != nil && f.Exchange == 0:
		if says.Credit != nil {
			for _, it := range s.open {
				signal(it.more)
			}
		}
		return nil
	case took.Late || it == nil:
		return nil
	case says == nil:
		it.came = append(it.came, f.Data)
	case says.Credit != nil:
		signal(it.more)
		return nil
	case says.Answer != nil:
		it.answer = says.Answer
	case says.Cancel:
		it.lost = true
	}
	it.whole = it.whole || (took.Whole && !it.lost)
	signal(it.news)
	s.settled(it)
	return nil
}

// settled forgets it where the ledger says that it is over; s.mu is held.
func (s *Stream) settled(it *exchange) {
	if s.ledger.IsOpen(it.number) || s.open[it.number] == nil {
		return
	}
	delete(s.open, it.number)
	close(it.gone)
	if it.own {
		if it.guest {
			s.guests--
		}
		close(s.turn)
		s.turn = make(chan struct{})
	}
}

// ---------------------------------------------------------------------------
// Writing
// ---------------------------------------------------------------------------

// write writes what is put until the stream is over, and says that this end
// is there.
func (s *Stream) write() {
	ping := time.NewTicker(pingEvery)
	defer ping.Stop()
	for {
		select {
		case <-s.over:
			return
		case <-ping.C:
			s.mu.Lock()
			s.say(0, &ls.Control{Ping: true})
			s.mu.Unlock()
		case <-s.wake:
		}
		for {
			s.mu.Lock()
			queue := s.queue
			s.queue = nil
			s.mu.Unlock()
			if len(queue) == 0 {
				break
			}
			for _, q := range queue {
				_ = s.conn.SetWriteDeadline(time.Now().Add(writtenWithin))
				if _, err := s.conn.Write(q.bytes); err != nil {
					s.end(err)
					return
				}
				if q.written != nil {
					close(q.written)
				}
			}
		}
	}
}

// put writes f down and queues it, and refuses one this end may not send;
// s.mu is held. written, when not nil, closes once it is written.
func (s *Stream) put(f ls.Frame, written chan struct{}) error {
	if s.why != nil {
		return ErrLost
	}
	bytes, err := f.Write()
	if err != nil {
		return err
	}
	if err := s.ledger.Sends(f); err != nil {
		return err
	}
	s.queue = append(s.queue, queued{bytes, written})
	signal(s.wake)
	return nil
}

// say puts a control frame this end always may; s.mu is held.
func (s *Stream) say(exchange uint32, c *ls.Control) {
	if s.why == nil {
		_ = s.put(ls.Frame{Exchange: exchange, Says: c}, nil)
	}
}

// send sends all of b in it, as its credit and the connection's allow, and
// answers once it is written: one piece of an exchange is on its way at a
// time, so that no exchange has the connection to itself. It ends with ctx,
// with the stream, and once the exchange is over or stop says so.
func (s *Stream) send(ctx context.Context, it *exchange, b []byte, stop func() bool) error {
	for len(b) > 0 {
		s.mu.Lock()
		switch {
		case s.why != nil:
			s.mu.Unlock()
			return ErrLost
		case !s.ledger.IsOpen(it.number), stop != nil && stop():
			s.mu.Unlock()
			return ErrOver
		}
		n := min(uint64(len(b)), ls.MaxDataBytes, s.ledger.MaySend(it.number))
		var written chan struct{}
		if n > 0 {
			written = make(chan struct{})
			if err := s.put(ls.Frame{Exchange: it.number, Data: b[:n:n]}, written); err != nil {
				s.mu.Unlock()
				return err
			}
			// The last of an answer ends its exchange.
			s.settled(it)
		}
		s.mu.Unlock()
		b = b[n:]
		// This piece written, or, with none to write, more credit.
		more, gone := it.more, it.gone
		if written != nil {
			more, gone = nil, nil
		}
		select {
		case <-written:
		case <-more:
		case <-gone:
		case <-s.over:
			return ErrLost
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// What the other end sent of an exchange
// ---------------------------------------------------------------------------

// Body is what the other end sends of one exchange, in order. Reading it is
// what lets the other end send more.
type Body struct {
	s   *Stream
	it  *exchange
	ctx context.Context
}

// Read reads what came, and waits where nothing has: io.EOF once all of it
// was read, ErrLost where the rest never comes, or the context's error.
func (b *Body) Read(p []byte) (int, error) {
	for {
		b.s.mu.Lock()
		it := b.it
		if len(it.came) > 0 {
			n := copy(p, it.came[0])
			if it.came[0] = it.came[0][n:]; len(it.came[0]) == 0 {
				it.came = it.came[1:]
			}
			b.s.gave(it, uint64(n))
			b.s.mu.Unlock()
			return n, nil
		}
		whole, lost := it.whole, it.lost
		b.s.mu.Unlock()
		switch {
		case whole:
			return 0, io.EOF
		case lost:
			return 0, ErrLost
		}
		select {
		case <-it.news:
		case <-b.ctx.Done():
			return 0, b.ctx.Err()
		}
	}
}

// gave gives back n of it's credit, which was read, once it is worth a
// frame; s.mu is held.
func (s *Stream) gave(it *exchange, n uint64) {
	it.taken += n
	if it.taken < creditAfter || it.whole || !s.ledger.IsOpen(it.number) {
		return
	}
	s.say(it.number, &ls.Control{Credit: &it.taken})
	it.taken = 0
}

// ---------------------------------------------------------------------------
// Asking
// ---------------------------------------------------------------------------

// Reply is how the other end answers what this one asked.
type Reply struct {
	Status int
	// Bytes is how long the answer is, nil for one that goes on until its
	// end.
	Bytes *uint64
	// Body is the answer, which is read, or Close says that it is not.
	Body *Body
}

// Close says that nobody waits for what is left of the answer.
func (r *Reply) Close() { r.Body.s.cancel(r.Body.it) }

// Ask asks op of the other end, header being whose call it is, or "", and
// answers its answer as it begins; the answer's body is read under ctx too.
// It waits while as many exchanges are open as may be: those a run is held
// by have the last of Locus's to themselves. An error is ErrUnsent where
// nothing of it was sent, ErrLost where nobody can say what became of it,
// and ctx's where that ended first, when the other end is told that nobody
// waits.
func (s *Stream) Ask(ctx context.Context, op, header string, body []byte) (*Reply, error) {
	it, err := s.opens(ctx, op, header, len(body))
	if err != nil {
		return nil, err
	}
	answered := func() bool { return it.answer != nil }
	if err := s.send(ctx, it, body, answered); err != nil && !errors.Is(err, ErrOver) {
		s.cancel(it)
		return nil, err
	}
	for {
		s.mu.Lock()
		answer, lost := it.answer, it.lost
		s.mu.Unlock()
		switch {
		case answer != nil:
			return &Reply{Status: int(answer.Status), Bytes: answer.Bytes, Body: &Body{s: s, it: it, ctx: ctx}}, nil
		case lost:
			return nil, ErrLost
		}
		select {
		case <-it.news:
		case <-ctx.Done():
			s.cancel(it)
			return nil, ctx.Err()
		}
	}
}

// opens opens an exchange that asks for op, once one is free.
func (s *Stream) opens(ctx context.Context, op, header string, bytes int) (*exchange, error) {
	guest := s.o.Own == ls.Locus && !ls.Reserved(op)
	for {
		s.mu.Lock()
		if s.why != nil || ctx.Err() != nil {
			s.mu.Unlock()
			return nil, ErrUnsent
		}
		if s.ledger.Count(s.o.Own) < ls.MaxExchanges && (!guest || s.guests < ls.MaxExchanges-ls.ReservedExchanges) {
			break
		}
		turn := s.turn
		s.mu.Unlock()
		select {
		case <-turn:
		case <-s.over:
		case <-ctx.Done():
		}
	}
	number, ok := s.ledger.Next()
	if !ok {
		s.mu.Unlock()
		s.end(errNumbers)
		return nil, ErrUnsent
	}
	it := s.newExchange(number)
	it.own, it.guest = true, guest
	err := s.put(ls.Frame{Exchange: number, Says: &ls.Control{Open: &ls.Open{Op: op, Bytes: uint64(bytes), Header: header}}}, nil)
	if err == nil {
		s.open[number] = it
		if guest {
			s.guests++
		}
	}
	s.mu.Unlock()
	if err != nil {
		return nil, ErrUnsent
	}
	return it, nil
}

func (s *Stream) newExchange(number uint32) *exchange {
	return &exchange{number: number, news: make(chan struct{}, 1), more: make(chan struct{}, 1), gone: make(chan struct{})}
}

// cancel says, of an exchange that is open, that this end is done with it.
func (s *Stream) cancel(it *exchange) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.open[it.number] != it {
		return
	}
	it.lost = true
	s.say(it.number, &ls.Control{Cancel: true})
	s.settled(it)
}

// ---------------------------------------------------------------------------
// Answering
// ---------------------------------------------------------------------------

// Asked is what the other end asks.
type Asked struct {
	Op string
	// Header is whose call it is, "" for what is the asking end's own.
	Header string
	// Bytes is how long the question is.
	Bytes uint64

	s  *Stream
	it *exchange
}

// asked takes an exchange the other end opened; s.mu is held.
func (s *Stream) asked(number uint32, open ls.Open, whole bool) {
	it := s.newExchange(number)
	it.whole = whole
	s.open[number] = it
	a := &Asked{Op: open.Op, Header: open.Header, Bytes: open.Bytes, s: s, it: it}
	go func() {
		defer s.cancel(it)
		s.o.Serve(a)
	}()
}

// Gone closes once whoever asked waits for no answer, or was answered.
func (a *Asked) Gone() <-chan struct{} { return a.it.gone }

// Question reads the whole question, of max bytes at the most: false for a
// longer one, of which nothing is read.
func (a *Asked) Question(ctx context.Context, max int) ([]byte, bool, error) {
	if a.Bytes > uint64(max) {
		return nil, false, nil
	}
	b, err := io.ReadAll(&Body{s: a.s, it: a.it, ctx: ctx})
	return b, true, err
}

// Answer answers with status and body, and answers once all of it is
// written.
func (a *Asked) Answer(ctx context.Context, status int, body []byte) error {
	if err := a.Begin(status, ls.Counted(len(body))); err != nil {
		return err
	}
	return a.Write(ctx, body)
}

// Begin answers with status and a body that Write writes: of bytes, or, nil,
// of nobody knows how many, until End. One that is not whole as its Serve
// returns is cancelled.
func (a *Asked) Begin(status int, bytes *uint64) error {
	a.s.mu.Lock()
	defer a.s.mu.Unlock()
	if a.s.open[a.it.number] != a.it {
		return ErrOver
	}
	err := a.s.put(ls.Frame{Exchange: a.it.number, Says: &ls.Control{Answer: &ls.Answer{Status: uint16(status), Bytes: bytes}}}, nil)
	a.s.settled(a.it)
	return err
}

// Write writes more of an answer that Begin began, and answers once it is
// written.
func (a *Asked) Write(ctx context.Context, b []byte) error { return a.s.send(ctx, a.it, b, nil) }

// End ends an answer that Begin began with no length.
func (a *Asked) End() error {
	a.s.mu.Lock()
	defer a.s.mu.Unlock()
	if a.s.open[a.it.number] != a.it {
		return ErrOver
	}
	err := a.s.put(ls.Frame{Exchange: a.it.number, Says: &ls.Control{End: true}}, nil)
	a.s.settled(a.it)
	return err
}
