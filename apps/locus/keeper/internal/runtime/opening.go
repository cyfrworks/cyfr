// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bufio"
	"context"
	"errors"
	"io"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/homekeys"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// endsAfter is how long a home may be silent before everything it runs here
// ends.
const endsAfter = locusstream.EndsAfterMs * time.Millisecond

// reportsAtOnce is how many of a home's questions the keeper is asked at once.
const reportsAtOnce = 4

// Opening is one opening of a home as its runs here have it: what they reach
// the home by, and all they reach. A run is started for one opening and never
// changes it, so no call of its can reach another home, or a later opening of
// its own: the opening's streams are the only ones it has.
//
// An opening has one stream at a time, or none for a while: whatever asks
// waits for the next. It ends once the home was not heard for endsAfter, once
// a later one takes over, or once the home is known here no more, and does
// not begin again.
type Opening struct {
	// Home is the home's id, which begins every id it gives.
	Home string
	Of   locusstream.Opening

	// worker is the key the home and this service have, and seal the one of
	// it that the home seals each attempt's keys to.
	worker macenvelope.Key
	seal   macenvelope.Key
	events *Forwarder
	// signs is the Locus's own signature of a statement of package recipient
	// (Homes.welcomed), nil for an opening that no Locus welcomed.
	signs func(statement string) string
	// ctx ends with the opening.
	ctx context.Context
	end context.CancelFunc
	// clock is the time since the machine started, its sleep among it.
	clock func() time.Duration
	// starts has a place for each of its starts under way, orders for each
	// kill and each ask for its attempts that the service has not read, and
	// reports for each question of its home's that the keeper has, those of
	// the openings before it among them (home.reports): a home that asks and
	// lets go, however fast, has no more of any here.
	starts, orders, reports chan struct{}

	mu     sync.Mutex
	live   *stream.Stream
	turned chan struct{} // closed, and another made, as live changes
	heard  time.Duration
}

// NewOpening is an opening of home, under the worker key the two have, as its
// first hello is taken: it lasts no longer than ctx. Its home's silence is
// timed on clock, since the machine started where that is nil.
func NewOpening(ctx context.Context, home string, of locusstream.Opening, worker macenvelope.Key, clock func() time.Duration) *Opening {
	if clock == nil {
		clock = homekeys.SinceStart
	}
	o := &Opening{
		Home: home, Of: of, worker: worker, seal: workerauth.DispatchSealKey(worker),
		starts: make(chan struct{}, locusstream.MaxExchanges), orders: make(chan struct{}, locusstream.MaxExchanges), reports: make(chan struct{}, reportsAtOnce),
		clock: clock, turned: make(chan struct{}), heard: clock(),
	}
	o.ctx, o.end = context.WithCancel(ctx)
	return o
}

// Ended is whether the opening is over.
func (o *Opening) Ended() bool { return o.ctx.Err() != nil }

// owns is whether id is one the home gave: every id that crosses names its
// home first (contracts/vectors/instance_wire.json).
func (o *Opening) owns(id string) bool {
	return len(id) > len(o.Home)+1 && id[:len(o.Home)] == o.Home && id[len(o.Home)] == '/'
}

// errNoLocus is an opening that has nobody's key to sign with.
var errNoLocus = errors.New("runtime: this opening has no Locus to vouch for its runners")

// vouch is the Locus's word that public is the key r's runner drew for that
// attempt of the home's: what the home's teller takes before it seals a
// credential's value to the key.
func (o *Opening) vouch(public string, r recipient.Runner) (string, error) {
	if o.signs == nil {
		return "", errNoLocus
	}
	statement, err := recipient.RunnerStatement(public, r)
	if err != nil {
		return "", err
	}
	return o.signs(statement), nil
}

// hears writes down that the home was heard, and answers whether it still
// has its opening: false, it had been silent for too long, or it ended.
func (o *Opening) hears() bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	now := o.clock()
	if o.Ended() || now-o.heard >= endsAfter {
		return false
	}
	o.heard = now
	return true
}

// silentFor is how long the home was not heard.
func (o *Opening) silentFor() time.Duration {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.clock() - o.heard
}

// attach makes s the opening's stream; what it had before is over.
func (o *Opening) attach(s *stream.Stream) {
	o.mu.Lock()
	before := o.live
	o.live = s
	close(o.turned)
	o.turned = make(chan struct{})
	o.mu.Unlock()
	if before != nil {
		before.Close()
	}
}

// detach is s's end, where it is still the opening's stream.
func (o *Opening) detach(s *stream.Stream) {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.live == s {
		o.live = nil
	}
}

// close ends the opening and its stream.
func (o *Opening) close() {
	o.end()
	o.attach(nil)
}

// ask asks op of the home, over the stream it has or, by ctx, the next it
// makes: an exchange none of which was sent is asked again over that one.
// Its error is stream.ErrUnsent where nothing of it was sent.
func (o *Opening) ask(ctx context.Context, op, header string, body []byte) (*stream.Reply, error) {
	for {
		o.mu.Lock()
		s, turned := o.live, o.turned
		o.mu.Unlock()
		if s != nil {
			reply, err := s.Ask(ctx, op, header, body)
			if !errors.Is(err, stream.ErrUnsent) || ctx.Err() != nil {
				return reply, err
			}
			o.detach(s)
		}
		select {
		case <-turned:
		case <-ctx.Done():
			return nil, stream.ErrUnsent
		case <-o.ctx.Done():
			return nil, stream.ErrUnsent
		}
	}
}

// Posted is what one call came to: the home's status and answer, or none.
type Posted struct {
	// Status is the home's status, 0 when none reached the service.
	Status int
	// Body is the answer's bytes, read up to hostapi.MaxAnswerBytes; none
	// for a refusal past that bound.
	Body []byte
	// Unsent is a call of which nothing was sent: the home had no stream
	// before the call's context ended, so nothing of it happened.
	Unsent bool
}

// Room is what an answer asks of the count as its first piece is read, for
// the whole answer: the length it declares, or the answer bound when it
// declares none or more. True keeps the answer; false stops its read, and
// the answer is then one that did not arrive.
type Room func(bytes int64) bool

// comesWithin is how long the rest of an answer has to come once it has its
// room: a home that says how long its answer is, and then nothing, holds what the
// others wait for no longer. It leaves of the 15 seconds that anybody may be kept
// waiting what a runner has that takes nothing (keeperclient.WriteBound).
const comesWithin = 10 * time.Second

// Post asks the home for one host call of callback, its signed header ("" for
// the service's own) and its body, once, by ctx's deadline (the callback's
// timeout): the home's status and the answer's bytes; no status where the
// home cannot say, for a 200 answer past the bound, one room refused, or an
// answer whose read failed (its stream lost, or not read whole by the
// deadline, or within comesWithin of its room), whatever its status; and Unsent
// where nothing was sent. A
// refusal, any status but 200, keeps its status where its body was past the
// bound or room refused it, with none of its body: its status is what a
// refusal says. room, when not nil, is asked once, before any of the answer
// is kept; an answer with no body asks for nothing.
//
// Nothing a call carries (its header, its body, its answer) is logged or
// shows in any error the opening answers.
func (o *Opening) Post(ctx context.Context, callback, header string, body []byte, room Room) Posted {
	if !hostapi.Known(callback) {
		return Posted{Unsent: true}
	}
	ctx, stop := context.WithCancel(ctx)
	defer stop()
	reply, err := o.ask(ctx, callback, header, body)
	if err != nil {
		return Posted{Unsent: errors.Is(err, stream.ErrUnsent)}
	}
	defer reply.Close()
	answer, reading := readAnswer(reply, stop, room)
	switch {
	case reading == answerRead:
		return Posted{Status: reply.Status, Body: answer}
	case reading == answerUnkept && reply.Status != 200:
		return Posted{Status: reply.Status}
	default:
		return Posted{}
	}
}

// Open asks as Post does and answers the home's reply as it begins, whose
// body is the caller's to read and close; an error where no status reached
// the service, whether or not anything of the call was sent.
func (o *Opening) Open(ctx context.Context, callback, header string, body []byte) (*stream.Reply, error) {
	if !hostapi.Known(callback) {
		return nil, stream.ErrUnsent
	}
	return o.ask(ctx, callback, header, body)
}

// answerReading is how an answer's body read.
type answerReading int

const (
	// answerRead: whole, within the bound.
	answerRead answerReading = iota
	// answerUnkept: past the bound, or refused its room, so none of it was
	// kept; a refusal's status still stands.
	answerUnkept
	// answerFailed: its read failed before its end, so it did not arrive.
	answerFailed
)

// declared is how long an answer is as far as it says, held to the most one
// may be.
func declared(reply *stream.Reply) int64 {
	if n := reply.Bytes; n != nil && *n >= 1 && *n <= hostapi.MaxAnswerBytes {
		return int64(*n)
	}
	return hostapi.MaxAnswerBytes
}

// readAnswer reads the reply's body within hostapi.MaxAnswerBytes, room asked
// once before any of it is kept, and answers it, or why not. stop ends the
// context the reply is read under, and is called where the body has not come
// within comesWithin of its room.
func readAnswer(reply *stream.Reply, stop context.CancelFunc, room Room) ([]byte, answerReading) {
	r := bufio.NewReader(io.LimitReader(reply.Body, hostapi.MaxAnswerBytes+1))
	if _, err := r.Peek(1); errors.Is(err, io.EOF) {
		return nil, answerRead
	} else if err != nil {
		return nil, answerFailed
	}
	if room != nil && !room(declared(reply)) {
		return nil, answerUnkept
	}
	defer time.AfterFunc(comesWithin, stop).Stop()
	answer, err := io.ReadAll(r)
	switch {
	case err != nil:
		return nil, answerFailed
	case len(answer) > hostapi.MaxAnswerBytes:
		return nil, answerUnkept
	}
	return answer, answerRead
}

// callWindow is a host call's own window, the callback's timeout.
const callWindow = time.Duration(hostapi.TimeoutMs) * time.Millisecond

// forward hands the home's forwarder one event a runner of its sent.
func (o *Opening) forward(e runnerwire.Event) { o.events.Forward(e) }
