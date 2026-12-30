// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package stream runs one end of the stream between a home and the runtime
// of its Locus over a connection: how the two make the connection and greet
// one another (greet.go), and the exchanges either opens on it once the hello
// is welcomed (Stream). Package locusstream has the frames and the rules
// each end is held to.
//
// What comes is kept for whoever its exchange is of, who lends the other end
// more for what they read of it and for nothing else: so there is never more
// here than the connection's credit that nobody read.
package stream

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"slices"
	"sync"
	"time"

	ls "github.com/cyfr/locus/keeper/internal/wire/locusstream"
)

const (
	pingEvery = ls.PingEveryMs * time.Millisecond
	// writtenWithin is how long the other end may take to take one frame
	// before the stream is over: it is as good as silent. heardWithin is how
	// long it may take to send one, however slowly it does.
	writtenWithin = ls.EndsAfterMs * time.Millisecond
	heardWithin   = ls.EndsAfterMs * time.Millisecond
	// maxSaid is the most bytes of frames without data that wait to be
	// written: more than all exchanges there may be need at once.
	maxSaid = 1 << 20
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
	// errSilent is a stream whose other end was not heard in time, and
	// errBehind one whose other end does not take what it is sent.
	errSilent = errors.New("stream: nothing is heard")
	errBehind = errors.New("stream: the other end takes nothing")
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
	// Serve answers what the other end asks, each on a goroutine of its own,
	// and no more of them at once than may be open: one asked past that waits
	// until another returns, whoever still waits for that. What it leaves
	// unanswered is cancelled as it returns.
	Serve func(*Asked)
	// Lends is the most that is lent at once to exchanges beyond their first, of
	// what there is to spare (locusstream.Spare), and all of that where it is nil.
	Lends func() uint64
	// Context is the longest that work for the other end lasts
	// (Asked.Context); context.Background() where it is nil.
	Context context.Context
}

// Stream is one end of a stream whose hello was welcomed. Every exchange that
// may be open has room of its own here, and one that is read on is lent more
// of what is left (took): so one that takes nothing keeps no other waiting,
// however many do.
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
	// open are the exchanges that are open.
	open map[uint32]*exchange
	// asks is how many of this end's own somebody is at, from their opening
	// until their answer was read or let go of, and guests how many of those
	// are none of the reserved.
	asks, guests int
	// served is how many of the other end's somebody is at, and waiting what
	// it asks that nobody is free for, in its order.
	served  int
	waiting []*Asked
	// spare is what may still be lent to exchanges beyond their first, and
	// taken what was taken in all and not given back.
	spare, taken uint64
	// queue is what waits to be written, and said how many bytes of it, and
	// of what is being written, are no data.
	queue []queued
	said  int
	// wake says that the queue has something; turn is closed, and another
	// made, as somebody is through with an exchange of this end's.
	wake chan struct{}
	turn chan struct{}
}

type queued struct {
	bytes   []byte
	says    bool
	written chan struct{} // nil where nobody waits for it
}

// exchange is one that somebody here is at, or will be. The stream's mutex
// holds it.
type exchange struct {
	number uint32
	own    bool
	guest  bool
	// left is that whoever was at it is through with it.
	left bool
	// came is what came and was not read, in one piece however many frames it
	// came in, whole that nothing more comes, and lost that nobody can say.
	came  bytes.Buffer
	whole bool
	lost  bool
	// window is the most the other end may have sent that was not read, and
	// taken what was read and not given back.
	window, taken uint64
	answer        *ls.Answer
	// news says that one of the above changed, and more that this end may
	// send more.
	news chan struct{}
	more chan struct{}
	// gone closes once the exchange is over, whoever ended it, and stop, of
	// one the other end asks, ends the work for it then.
	gone chan struct{}
	stop context.CancelFunc
}

// over tells whoever is at it that it is over; the stream's mutex is held.
func (it *exchange) over() {
	close(it.gone)
	if it.stop != nil {
		it.stop()
	}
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
	if o.Context == nil {
		o.Context = context.Background()
	}
	return &Stream{o: o, conn: conn, over: make(chan struct{}), ledger: ls.NewLedger(o.Own), open: map[uint32]*exchange{},
		spare: ls.Spare, wake: make(chan struct{}, 1), turn: make(chan struct{})}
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
	s.ends(why)
}

// ends is end; s.mu is held.
func (s *Stream) ends(why error) {
	if s.why != nil {
		return
	}
	s.why = why
	close(s.over)
	_ = s.conn.Close()
	for _, it := range s.open {
		it.lost = !it.whole
		it.over()
		signal(it.news)
	}
	clear(s.open)
	s.queue, s.waiting = nil, nil
}

// ---------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------

func (s *Stream) read() error {
	r := bufio.NewReaderSize(s.conn, 64<<10)
	for {
		_ = s.conn.SetReadDeadline(time.Now().Add(heardWithin))
		f, err := ReadFrame(r)
		if errors.Is(err, os.ErrDeadlineExceeded) {
			return errSilent
		}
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
	switch says := f.Says; {
	case says == nil && (took.Late || it == nil || it.left):
		// Nobody is left to read it.
		s.took(nil, len(f.Data))
		return nil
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
		it.came.Write(f.Data)
	case says.Credit != nil:
		signal(it.more)
		return nil
	case says.Answer != nil:
		it.answer = says.Answer
		// Whoever still sends the question may stop.
		signal(it.more)
	case says.Cancel:
		it.lost = true
	}
	it.whole = it.whole || (took.Whole && !it.lost)
	signal(it.news)
	s.settled(it)
	return nil
}

// settled forgets it where the ledger says that it is over; s.mu is held.
// Nobody reads what is left of a question that nobody waits for.
func (s *Stream) settled(it *exchange) {
	if s.ledger.IsOpen(it.number) || s.open[it.number] == nil {
		return
	}
	delete(s.open, it.number)
	it.over()
	if !it.own {
		s.lets(it)
		s.waiting = slices.DeleteFunc(s.waiting, func(a *Asked) bool { return a.it == it })
	}
}

// took gives back the credit of n bytes that were read, or never will be, once
// it is worth a frame: of all exchanges, and of it, where more of it may come.
// One that keeps on being read is lent more each time, while there is any to
// spare. s.mu is held.
func (s *Stream) took(it *exchange, n int) {
	s.taken += uint64(n)
	if it != nil && !it.whole && !it.lost && s.ledger.IsOpen(it.number) {
		it.taken += uint64(n)
		if it.taken >= it.window/2 {
			more := min(it.window, ls.ExchangeCredit-it.window, s.lends())
			it.window += more
			s.spare -= more
			credit := it.taken + more
			it.taken = 0
			s.say(it.number, &ls.Control{Credit: &credit})
		}
	}
	if s.taken >= ls.ConnectionOwed {
		credit := s.taken
		s.taken = 0
		s.say(0, &ls.Control{Credit: &credit})
	}
}

// lends is what may be lent now; s.mu is held.
func (s *Stream) lends() uint64 {
	if s.o.Lends == nil {
		return s.spare
	}
	lent, most := ls.Spare-s.spare, s.o.Lends()
	return min(s.spare, max(most, lent)-lent)
}

// lets has nobody read any more of it: what it was lent is another's to have,
// once for each exchange; s.mu is held.
func (s *Stream) lets(it *exchange) {
	if it.left {
		return
	}
	it.left = true
	unread := it.came.Len()
	if unread > 0 {
		// What was not read of it is missing to whoever reads on.
		it.whole, it.lost = false, true
	}
	it.came = bytes.Buffer{}
	s.spare += it.window - ls.ExchangeFirst
	s.took(nil, unread)
	if it.own {
		s.asks--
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
				if q.says {
					s.mu.Lock()
					s.said -= len(q.bytes)
					s.mu.Unlock()
				}
				if q.written != nil {
					close(q.written)
				}
			}
		}
	}
}

// put writes f down and queues it, and refuses one this end may not send;
// s.mu is held. written, when not nil, closes once it is written. The stream is
// over where more waits to be said than ever may.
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
	if f.Says != nil {
		if s.said += len(bytes); s.said > maxSaid {
			s.ends(errBehind)
			return ErrLost
		}
	}
	s.queue = append(s.queue, queued{bytes, f.Says != nil, written})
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
func (s *Stream) send(ctx context.Context, it *exchange, b []byte, stop func() bool, went func()) error {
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
			if went != nil {
				went()
			}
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
		if it.came.Len() > 0 {
			n, _ := it.came.Read(p)
			b.s.took(it, n)
			b.s.mu.Unlock()
			return n, nil
		}
		whole, lost := it.whole, it.lost
		if it.own && (whole || lost) {
			b.s.lets(it)
		}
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

// Await waits until something came that was not read, or nothing more will: the
// next Read does not wait. It answers the context's error where that ended first.
func (b *Body) Await() error {
	for {
		b.s.mu.Lock()
		it := b.it
		ready := it.came.Len() > 0 || it.whole || it.lost
		b.s.mu.Unlock()
		if ready {
			return nil
		}
		select {
		case <-it.news:
		case <-b.ctx.Done():
			return b.ctx.Err()
		}
	}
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
	// Body is the answer, which is read whole, or Close says that it is not:
	// until then its exchange is one of those there may be.
	Body *Body
}

// Close says that nobody waits for what is left of the answer.
func (r *Reply) Close() { r.Body.s.leaves(r.Body.it) }

// leaves is whoever is at it letting go of it.
func (s *Stream) leaves(it *exchange) {
	s.cancel(it)
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lets(it)
}

// Ask asks op of the other end, header being whose call it is, or "", and
// answers its answer as it begins; the answer's body is read under ctx too.
// It waits while somebody is at as many exchanges as may be open: those a run is
// held by have the last of Locus's to themselves. An error is ErrUnsent where
// nothing of it was sent, ErrLost where nobody can say what became of it,
// and ctx's where that ended first, when the other end is told that nobody
// waits.
func (s *Stream) Ask(ctx context.Context, op, header string, body []byte) (*Reply, error) {
	return s.AskOnce(ctx, op, header, &Question{Body: body})
}

// Question is what one exchange asks, which is let go of once it was sent: whoever
// waits for the answer, however long, does not hold it.
type Question struct {
	Body []byte
	// Went, where it is not nil, hears each time that some of it was written, and
	// Sent once it is let go of.
	Went, Sent func()
}

// AskOnce is Ask of q.
func (s *Stream) AskOnce(ctx context.Context, op, header string, q *Question) (*Reply, error) {
	it, err := s.opens(ctx, op, header, len(q.Body))
	if err != nil {
		return nil, err
	}
	answered := func() bool { return it.answer != nil }
	if err := s.send(ctx, it, q.Body, answered, q.Went); err != nil && !errors.Is(err, ErrOver) {
		s.leaves(it)
		return nil, err
	}
	q.Body = nil
	if q.Sent != nil {
		q.Sent()
	}
	for {
		s.mu.Lock()
		answer, lost := it.answer, it.lost
		if answer != nil && it.whole && it.came.Len() == 0 {
			// It has nothing to read.
			s.lets(it)
		}
		s.mu.Unlock()
		switch {
		case answer != nil:
			return &Reply{Status: int(answer.Status), Bytes: answer.Bytes, Body: &Body{s: s, it: it, ctx: ctx}}, nil
		case lost:
			s.leaves(it)
			return nil, ErrLost
		}
		select {
		case <-it.news:
		case <-ctx.Done():
			s.leaves(it)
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
		if s.asks < ls.MaxExchanges && (!guest || s.guests < ls.MaxExchanges-ls.ReservedExchanges) {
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
		s.asks++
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
	return &exchange{number: number, window: ls.ExchangeFirst, news: make(chan struct{}, 1), more: make(chan struct{}, 1), gone: make(chan struct{})}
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

	s   *Stream
	it  *exchange
	ctx context.Context
}

// asked takes an exchange the other end opened; s.mu is held.
func (s *Stream) asked(number uint32, open ls.Open, whole bool) {
	it := s.newExchange(number)
	it.whole = whole
	s.open[number] = it
	a := &Asked{Op: open.Op, Header: open.Header, Bytes: open.Bytes, s: s, it: it}
	a.ctx, it.stop = context.WithCancel(s.o.Context)
	if s.served == ls.MaxExchanges {
		s.waiting = append(s.waiting, a)
		return
	}
	s.served++
	go s.serve(a)
}

// serve has a answered, and then what waits longest for somebody to be free.
func (s *Stream) serve(a *Asked) {
	defer func() {
		s.leaves(a.it)
		s.mu.Lock()
		defer s.mu.Unlock()
		if len(s.waiting) == 0 {
			s.served--
			return
		}
		next := s.waiting[0]
		s.waiting = s.waiting[1:]
		go s.serve(next)
	}()
	s.o.Serve(a)
}

// Context is what the work for the question lasts no longer than: it ends as
// Gone closes, and with the stream's own (Options.Context). An answer is
// written under another, since its last byte ends the exchange.
func (a *Asked) Context() context.Context { return a.ctx }

// Gone closes once whoever asked waits for no answer, or was answered.
func (a *Asked) Gone() <-chan struct{} { return a.it.gone }

// Question reads the whole question, Bytes long, which its caller bounds first; went is
// called as each part of it comes.
func (a *Asked) Question(ctx context.Context, went func()) ([]byte, error) {
	b := make([]byte, a.Bytes)
	body := &Body{s: a.s, it: a.it, ctx: ctx}
	for at := 0; at < len(b); {
		n, err := body.Read(b[at:])
		if err != nil {
			return nil, err
		}
		at += n
		went()
	}
	// One that was let go of is not whole, though all of it came.
	if _, err := body.Read(nil); err != io.EOF {
		return nil, err
	}
	return b, nil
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
func (a *Asked) Write(ctx context.Context, b []byte) error { return a.s.send(ctx, a.it, b, nil, nil) }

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
