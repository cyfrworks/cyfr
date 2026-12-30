// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"errors"
	"io"
	"net/http"
	"sync"
	"sync/atomic"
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
	// runners is how many runners hold a run of the opening's.
	runners atomic.Int64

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

// lentEach is what an opening's stream is lent beyond every exchange's first for
// each runner that it has.
const lentEach = 192 << 10

// lends is what the opening's stream is lent (stream.Options.Lends): what no runner
// reads yet is as much as its runners can be handed soon, and no more.
func (o *Opening) lends() uint64 { return uint64(max(o.runners.Load(), 1)) * lentEach }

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
func (o *Opening) ask(ctx context.Context, op, header string, q *stream.Question) (*stream.Reply, error) {
	for {
		o.mu.Lock()
		s, turned := o.live, o.turned
		o.mu.Unlock()
		if s != nil {
			reply, err := s.AskOnce(ctx, op, header, q)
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
	// Body is the answer's bytes, at most smallAnswer; none for a refusal
	// past that bound.
	Body []byte
	// Unsent is a call of which nothing was sent: the home had no stream
	// before the call's context ended, so nothing of it happened.
	Unsent bool
}

const (
	// smallAnswer is the longest answer the service reads for itself, to its own
	// calls and reports, and the longest refusal of an attached fetch.
	smallAnswer = 64 << 10
	// pinAnswer is the longest answer to a runner's call for a pin, and what the
	// relay may keep of the front of any answer it reads as it passes: every call a
	// runner may have open may be one.
	pinAnswer = 4 << 10
)

// Post asks the home for one host call of callback, its signed header ("" for
// the service's own) and its body, once, by ctx's deadline (the callback's
// timeout): the home's status and the answer's bytes; no status where the
// home cannot say, for a 200 answer past smallAnswer, or an answer whose read
// failed (its stream lost, or not read whole by the deadline), whatever its
// status; and Unsent where nothing was sent. A refusal, any status but 200,
// keeps its status where its body was past the bound, with none of its body:
// its status is what a refusal says.
//
// Nothing a call carries (its header, its body, its answer) is logged or
// shows in any error the opening answers.
func (o *Opening) Post(ctx context.Context, callback, header string, body []byte) Posted {
	reply, err := o.Open(ctx, callback, header, &stream.Question{Body: body})
	if err != nil {
		return Posted{Unsent: errors.Is(err, stream.ErrUnsent)}
	}
	defer reply.Close()
	if n := reply.Bytes; n != nil && *n > smallAnswer {
		return past(reply)
	}
	answer, err := io.ReadAll(io.LimitReader(reply.Body, smallAnswer+1))
	switch {
	case err != nil:
		return Posted{}
	case len(answer) > smallAnswer:
		return past(reply)
	}
	return Posted{Status: reply.Status, Body: answer}
}

// past is what a call came to whose answer is longer than is read: a refusal's
// status still says what it is, and any other answer did not arrive.
func past(reply *stream.Reply) Posted {
	if reply.Status != http.StatusOK {
		return Posted{Status: reply.Status}
	}
	return Posted{}
}

// Open asks q once, by ctx's deadline, and answers the home's reply as it begins,
// whose body is the caller's to read and close; an error where no status reached
// the service, whether or not anything of the call was sent.
func (o *Opening) Open(ctx context.Context, callback, header string, q *stream.Question) (*stream.Reply, error) {
	if !hostapi.Known(callback) {
		return nil, stream.ErrUnsent
	}
	return o.ask(ctx, callback, header, q)
}

// callWindow is a host call's own window, the callback's timeout.
const callWindow = time.Duration(hostapi.TimeoutMs) * time.Millisecond

// forward hands the home's forwarder one event a runner of its sent.
func (o *Opening) forward(e runnerwire.Event) { o.events.Forward(e) }
