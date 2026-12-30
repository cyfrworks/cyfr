// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"fmt"
	"net/http"
	goruntime "runtime"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/authority"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/limits"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/pinned"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// RelayParams start one runner's relay.
type RelayParams struct {
	Runner string
	Spawn  Spawn
	Log    Logger
	// Shared is what all of a service's relays share.
	Shared *Shared
}

// Shared is what a service and every relay of its have a part in: the room for what is
// asked, the places of the fetches that may have much on its way (far), and those of the
// documents that are being read.
type Shared struct {
	// handshakes is the room of the servers' that are under way (secured.handshakes).
	handshakes *asks
	asks       *asks
	// starts, kills and waits are the places of homes' questions: the starts that wait for
	// a runner, the kills, and what waits for its part of asks.
	starts, kills, waits *places
	far                  chan struct{}
	reads                chan struct{}
	// within is how long a home has to send a question.
	within time.Duration
}

const (
	// readsAtOnce is how many documents the service reads at once: what one holds as it
	// is read is many times its length.
	readsAtOnce = 2
	// callValues is the most values a call's envelope has, a guest's document among them
	// as one: v, op, args and the callback's few. deltaValues is that of one of a
	// push_deltas' items.
	callValues, deltaValues = 64, 16
)

// NewShared is what a service and its relays share.
func NewShared() *Shared {
	return &Shared{asks: newAsks(), handshakes: roomOf(handshakesRoom, handshakesShare, handshakeStands), starts: newPlaces(startsRoom), kills: newPlaces(killsRoom), waits: newPlaces(waitsRoom), far: make(chan struct{}, farAtOnce), reads: make(chan struct{}, readsAtOnce), within: bodyWithin}
}

// reading reads documents, in one of the places there are for that: do waits for
// nothing.
func (s *Shared) reading(do func()) {
	s.reads <- struct{}{}
	defer func() { <-s.reads }()
	do()
}

// binding is what an assign binds a relay to: the assignment, the attempt's
// opened keys and the opening its calls go to.
type binding struct {
	assignment assignment.Assignment
	keys       workerauth.AttemptKeys
	opening    *Opening
}

// bound is what the relay holds for one attempt: its identity, its keys,
// where its calls go and what bounds them, read from its assignment.
type bound struct {
	attempt          macenvelope.Message
	callKey, sealKey macenvelope.Key
	boot, member     string
	opening          *Opening
	limits           limits.Limits
	edge             authority.Egress
	deadline         uint64 // the assignment's, Unix milliseconds
	reagentRef       string
	pins             map[string]heldPin
}

// attemptFields are what of the attempt a call's header must name as the
// relay holds them; the assignment names the first five, and the service.
var attemptFields = []string{"athanor_id", "execution_id", "attempt", "fence", "generation", "service"}

// hostCallbacks are the host API's callbacks, which a runner's call's body
// must name (Prima.WorkerWire.read_request_body/2 of Prima.HostAPI).
var hostCallbacks = func() []string {
	var out []string
	for callback := range hostapi.Retries() {
		out = append(out, callback)
	}
	return out
}()

var (
	errRelayClosed = errors.New("closed")
	errBusy        = errors.New("busy")
	errMalformed   = errors.New("malformed")
	errUntaken     = errors.New("the runner takes nothing")
)

// relay is the service's end of one runner's relay: the only path a runner,
// which has no network of its own, has to its home. One goroutine
// holds its state; its handle hands it what the keeper carries on the relay
// stream (deliver), the stream's end (ended), each assignment (bind) and its
// own end (stop). What it writes back another writes in order (writes), so it takes
// what the runner sends whether or not the runner takes anything.
//
// Every host call the runner sends is verified before anything of it is
// posted, in the order runner_relay.json's call_checks decides them: a
// take_rate is the service's own and closes the channel; past max_calls
// not answered whole closes it; then the header under the attempt's call key, its
// window, the attempt, runner, boot and member it names against what the
// relay holds, the body it names, the body opening as the frame's
// operation, and a push_deltas' text events within the attempt's
// max_request_size. A call that passes is asked of the opening that started
// it, unchanged, by a poster of its own, and answered as its answer comes: with
// CYFR's status and body, or that no answer reached the service, whether or not
// anything of it was sent. The relay keeps no nonces: CYFR refuses one it has
// seen.
//
// What is for the runner is handed to it a piece at a time, one at once of all
// that comes for it (inTurn), and no answer is ever here whole. So a runner that
// takes nothing has one piece held for it, for as long as it lives, and no other
// runner waits for that.
//
// A fetch (fetch.go) goes to the address CYFR pins for it, or, naming a
// connection, is CYFR's own attached request, each checked again outside
// the runner and carried under the runner's credit.
//
// Its ordinary end, the runner closing its end of the stream, is quiet. Any
// other (a frame the codec refuses, a check that fails, a write that fails,
// the runner's own close, its panic) is its abnormal end, given as cause,
// which fails a runner still running.
type relay struct {
	in *mailbox[relayIn]
	// done closes once nothing of the relay runs: its goroutine and its
	// fetches' workers, whose context its end cancels first.
	done chan struct{}
	// cause is why it ended, nil for its ordinary end; set before done
	// closes.
	cause error
}

type relayIn struct {
	data          []byte
	ended         bool
	stop          bool
	bind          *binding
	reply         chan error
	answered      *answerWord
	fetch         *fetchWord
	fetchDeadline *uint64
	wrote         bool // the runner took a frame, or a write of one failed
	failed        bool
	room          *request // the room of the frame that comes, which waited for it
	stands        *request // it stood still while others waited
	gives         *uint64  // the fetch whose request did
	more          *uint64  // the fetch whose next piece its server has room for
}

// poster is one host call posted beside the relay, which hands its answer on as
// it comes.
type poster struct {
	re      uint64
	attempt string
	op      string
	fields  macenvelope.Message
	// asked is what an egress_pin asked with, kept with the pin it grants.
	asked *heldPin
	// reads is what the relay reads of the answer, nil for one of which it reads
	// nothing, or no more.
	reads *reading
	// asks is the room the call has until it was sent, and ctx the call's window.
	asks   *request
	ctx    context.Context
	cancel context.CancelFunc
}

// answerWord is one piece of a poster's answer, or with neither a status nor a
// piece that none arrived or no more of it does. written closes once the runner
// took it.
type answerWord struct {
	p       *poster
	status  int
	piece   []byte
	left    uint64
	written chan struct{}
}

// outgoing is what the relay writes: a frame, or with none its end of the stream.
type outgoing struct {
	frame   []byte
	written chan struct{} // closes once the runner took it, nil where nobody waits
}

type relayState struct {
	r   *relay
	p   RelayParams
	ctx context.Context

	channel *runnerwire.Channel
	root    string
	opening *Opening // the root's
	buffer  []byte
	// comes is the room of the frame that buffer begins, and waits that it waits for
	// it: until then none of what the runner sent since, owed so many words, is taken.
	comes    *request
	waits    bool
	owed     int
	attempts map[string]*bound
	calls    map[*poster]bool
	fetches  map[uint64]*fetch
	far      int // how many of its fetches are far
	workers  sync.WaitGroup
	// places are those of the fetches that have a connection (pinnedRequest.places).
	places *count.Count
	// turn is whose turn it is to hand the runner a piece (inTurn).
	turn chan struct{}
	// unread is what came with what the relay is at.
	unread []relayIn
	// out is what is to be written, in order, and flushed closes once nobody writes.
	// ahead is how many frames of it the runner did not take yet, and binds the bind
	// that waits until it took them all.
	out     *mailbox[outgoing]
	flushed chan struct{}
	ahead   int
	binds   *relayIn
}

func startRelay(p RelayParams) *relay {
	r := &relay{in: newMailbox[relayIn](), done: make(chan struct{})}
	ctx, cancel := context.WithCancel(context.Background())
	s := &relayState{r: r, p: p, ctx: ctx, attempts: map[string]*bound{}, calls: map[*poster]bool{},
		fetches: map[uint64]*fetch{}, places: count.New(runnerwire.ConnectionPlaces), turn: make(chan struct{}, 1),
		out: newMailbox[outgoing](), flushed: make(chan struct{})}
	writing, stop := context.WithCancel(context.Background())
	go s.writes(writing)
	go s.run(cancel, stop)
	return r
}

func (r *relay) deliver(data []byte) { r.in.Put(relayIn{data: data}) }
func (r *relay) ended()              { r.in.Put(relayIn{ended: true}) }
func (r *relay) stop()               { r.in.Put(relayIn{stop: true}) }

// bind binds the relay to b's attempt, before its assign is written:
// errMalformed for an assignment the keys do not name, errBusy while the
// last subtree's calls or fetches are open, errUntaken where the runner does not take
// the last of what was written for that within the time given, errRelayClosed once it
// ended.
func (r *relay) bind(b *binding, within time.Duration) error {
	reply := make(chan error, 1)
	r.in.Put(relayIn{bind: b, reply: reply})
	bound := time.NewTimer(within)
	defer bound.Stop()
	select {
	case err := <-reply:
		return err
	case <-bound.C:
		return errUntaken
	case <-r.done:
		select {
		case err := <-reply:
			return err
		default:
			return errRelayClosed
		}
	}
}

// run is the relay's goroutine. A panic in it is its abnormal end.
func (s *relayState) run(cancel, unwrite context.CancelFunc) {
	defer close(s.r.done)
	defer func() {
		// A room that came as the relay ended is nobody's, whether or not it was read.
		s.workers.Wait()
		for _, in := range append(s.unread, s.r.in.Take()...) {
			in.room.gone()
		}
	}()
	defer func() { unwrite(); <-s.flushed }()
	defer cancel()
	defer func() {
		s.comes.gone()
		s.of(nil)
	}()
	defer func() {
		if r := recover(); r != nil {
			why := "a panic"
			if re, ok := r.(goruntime.Error); ok {
				why = re.Error()
			}
			s.p.Log.Error("runner %s's relay failed (%s)", s.p.Runner, why)
			s.r.cause = errors.New("the relay failed")
		}
	}()
	for {
		<-s.r.in.C()
		for s.unread = s.r.in.Take(); len(s.unread) > 0; {
			in := s.unread[0]
			s.unread[0], s.unread = relayIn{}, s.unread[1:]
			if err, end := s.handle(in); end {
				s.r.cause = err
				return
			}
		}
	}
}

// writes writes what the relay has for the runner, for as long as that takes: until
// a write fails, which the relay hears, the relay's end of the stream is written, or
// ctx ends.
func (s *relayState) writes(ctx context.Context) {
	defer close(s.flushed)
	for {
		select {
		case <-s.out.C():
		case <-ctx.Done():
			return
		}
		for _, o := range s.out.Take() {
			if o.frame == nil {
				s.p.Spawn.CloseRelay()
				return
			}
			err := s.p.Spawn.Write(ctx, frame.StreamRelay, o.frame)
			s.r.in.Put(relayIn{wrote: true, failed: err != nil})
			if err != nil {
				return
			}
			if o.written != nil {
				close(o.written)
			}
		}
	}
}

// handle handles one input, and answers whether the relay ends, and why.
func (s *relayState) handle(in relayIn) (error, bool) {
	switch {
	case in.stop:
		return nil, true
	case in.ended:
		// The runner's end of the stream ended: its own end, heard as its
		// channel's close and its process's.
		return nil, true
	case in.bind != nil:
		s.binds = &in
		s.bindOnce()
	case in.answered != nil:
		return s.answer(in.answered)
	case in.fetch != nil:
		return s.onFetchWord(in.fetch)
	case in.fetchDeadline != nil:
		return s.onFetchDeadline(*in.fetchDeadline)
	case in.failed:
		s.p.Log.Warn("runner %s's relay failed: a write failed", s.p.Runner)
		return errors.New("closed: write_failed"), true
	case in.wrote:
		s.ahead--
		s.bindOnce()
	case in.stands != nil:
		if s.comes == in.stands {
			s.p.Log.Warn("runner %s stood still in the middle of a frame", s.p.Runner)
			return errors.New("closed: stood still"), true
		}
	case in.gives != nil:
		if ft := s.fetches[*in.gives]; ft != nil && !ft.done {
			ft.gave = true
			ft.cancel()
		}
	case in.more != nil:
		return s.askMore(*in.more)
	case in.room != nil:
		s.comes, s.waits = in.room, false
		return s.readIn(nil)
	case in.data != nil:
		s.owed++
		return s.readIn(in.data)
	}
	return nil, false
}

// of has the relay's runner hold a run of o's, or of none's.
func (s *relayState) of(o *Opening) {
	if s.opening != nil {
		s.opening.runners.Add(-1)
	}
	if s.opening = o; o != nil {
		o.runners.Add(1)
	}
}

// bindOnce answers the bind that waits, once the runner took all there was for it: one
// that takes nothing is given no other work.
func (s *relayState) bindOnce() {
	if s.binds != nil && s.ahead == 0 {
		s.binds.reply <- s.bindTo(s.binds.bind)
		s.binds = nil
	}
}

// bindTo binds the channel to b's attempt: a new channel for the first
// assignment; for a runner assigned again, the same channel's sequence
// carried to the new attempt, once nothing of the last subtree is open.
func (s *relayState) bindTo(b *binding) error {
	root, ok := boundOf(b.assignment, b.keys, b.opening)
	if !ok {
		return errMalformed
	}
	if s.channel == nil {
		channel, err := runnerwire.NewChannel(runnerwire.Service, b.assignment.Attempt)
		if err != nil {
			return errMalformed
		}
		s.channel = channel
	} else {
		if len(s.calls) > 0 || len(s.fetches) > 0 {
			return errBusy
		}
		if err := s.channel.Rebind(b.assignment.Attempt); errors.Is(err, runnerwire.ErrOpen) {
			return errBusy
		} else if err != nil {
			return errMalformed
		}
	}
	s.root = b.assignment.Attempt
	s.of(b.opening)
	s.attempts = map[string]*bound{b.assignment.Attempt: root}
	return nil
}

// boundOf is what the relay holds for a's attempt, under keys, its calls
// asked of o, or false where the keys do not name its attempt, or it is not
// one of o's: every id it gives names o's home, and it was given out by the
// opening o is.
func boundOf(a assignment.Assignment, keys workerauth.AttemptKeys, o *Opening) (*bound, bool) {
	for _, id := range []string{a.AthanorID, a.ExecutionID, a.Attempt, a.RootExecutionID} {
		if !o.owns(id) {
			return nil, false
		}
	}
	if a.ParentExecutionID != "" && !o.owns(a.ParentExecutionID) || a.Member != o.Of.Activation || a.Generation != o.Of.Generation {
		return nil, false
	}
	named := map[string]any{
		"athanor_id": a.AthanorID, "execution_id": a.ExecutionID, "attempt": a.Attempt,
		"fence": a.Fence, "generation": a.Generation, "service": a.Service,
	}
	for _, f := range attemptFields {
		if !sameField(named[f], keys.Attempt[f]) {
			return nil, false
		}
	}
	return &bound{
		attempt: keys.Attempt, callKey: keys.Call, sealKey: keys.Seal,
		boot: a.Boot, member: a.Member, opening: o, limits: a.Authority.Limits,
		edge: a.Authority.Egress, deadline: a.Deadline, reagentRef: a.Reagent.Ref,
		pins: map[string]heldPin{},
	}, true
}

// sameField compares two header fields, integers as integers whatever their
// Go type.
func sameField(a, b any) bool {
	ai, aInt := asUint(a)
	bi, bInt := asUint(b)
	if aInt || bInt {
		return aInt && bInt && ai == bi
	}
	as, aText := a.(string)
	bs, bText := b.(string)
	return aText && bText && as == bs
}

func asUint(v any) (uint64, bool) {
	switch n := v.(type) {
	case uint64:
		return n, true
	case int:
		return uint64(n), n >= 0
	case int64:
		return uint64(n), n >= 0
	}
	return 0, false
}

// readIn reads what the runner wrote, a frame at a time, and answers whether the
// relay ends. A frame longer than smallRequest has its room before it is taken: until
// then nothing more is taken of the runner, and it keeps nobody else waiting.
func (s *relayState) readIn(data []byte) (error, bool) {
	if s.channel == nil {
		// Nothing is assigned: a runner that speaks first is not one the
		// service runs.
		s.p.Log.Warn("runner %s wrote on its relay before its assignment", s.p.Runner)
		return errors.New("closed: unbound"), true
	}
	s.buffer = append(s.buffer, data...)
	if s.waits {
		return nil, false
	}
	s.comes.goes(nil)
	for n, begun := runnerwire.Begun(s.buffer); begun; n, begun = runnerwire.Begun(s.buffer) {
		if n > s.p.Shared.asks.longest() {
			return s.close(string(runnerwire.FrameTooLarge))
		}
		if n > smallRequest && s.comes == nil {
			home := s.opening.Home
			s.waits = true
			s.workers.Go(func() {
				stands := func(r *request) { s.r.in.Put(relayIn{stands: r}) }
				if room, ok := s.p.Shared.asks.take(s.ctx, home, s.p.Shared.asks.holds(n), stands); ok {
					s.r.in.Put(relayIn{room: room})
				}
			})
			return nil, false
		}
		whole := min(4+n, len(s.buffer))
		var frames []runnerwire.Frame
		var err error
		s.p.Shared.reading(func() { frames, _, err = s.channel.Decode(s.buffer[:whole]) })
		switch {
		case err != nil:
			code := string(runnerwire.Malformed)
			var refusal *runnerwire.Refusal
			if errors.As(err, &refusal) {
				if c, ok := runnerwire.CloseCode(*refusal); ok {
					code = c
				}
			}
			return s.close(code)
		case len(frames) == 0:
			// The rest of it is to come.
			s.takes()
			return nil, false
		}
		if s.buffer = s.buffer[whole:]; s.comes != nil {
			// What it was read from is let go of, whatever came behind it.
			s.buffer = bytes.Clone(s.buffer)
		}
		room := s.comes
		s.comes = nil
		if err, end := s.onFrame(frames[0], room); end {
			return err, true
		}
	}
	s.takes()
	return nil, false
}

// takes gives the spawn the relay's word for all that came.
func (s *relayState) takes() {
	for ; s.owed > 0; s.owed-- {
		s.p.Spawn.Taken()
	}
}

// onFrame handles one of the runner's frames, which has room until its request was
// sent on.
func (s *relayState) onFrame(f runnerwire.Frame, room *request) (error, bool) {
	switch f.Kind {
	case runnerwire.KindHostCall:
		return s.hostCall(f, room)
	case runnerwire.KindFetch:
		return s.fetchFrame(f, room)
	case runnerwire.KindFetchBody:
		return s.onFetchBody(f, room)
	}
	room.gone()
	switch f.Kind {
	case runnerwire.KindCredit:
		return s.onCredit(f.Re)
	case runnerwire.KindClose:
		s.p.Log.Warn("runner %s closed its relay: %s", s.p.Runner, f.Reason)
		return fmt.Errorf("the runner closed its relay: %s", f.Reason), true
	}
	return nil, false
}

// hostCall verifies one of the runner's host calls and posts it, or closes
// the channel naming why.
func (s *relayState) hostCall(f runnerwire.Frame, room *request) (_ error, end bool) {
	defer func() {
		if end {
			room.gone()
		}
	}()
	if f.Op == "take_rate" {
		return s.close("take_rate")
	}
	if len(s.calls) >= runnerwire.MaxCalls {
		return s.close("too_many_calls")
	}
	b := s.attempts[f.Attempt]
	fields, reason := s.verified(b, f)
	var args map[string]any
	if reason == "" {
		s.p.Shared.reading(func() { args, reason = checkedBody(b, fields, f) })
	}
	if reason != "" {
		return s.close(reason)
	}
	p := &poster{re: f.Seq, attempt: f.Attempt, op: f.Op, fields: fields, asked: asked(f.Op, args)}
	switch {
	case p.asked != nil:
		p.reads = &reading{half: workerauth.Answer}
	case p.op == "admit_child":
		p.reads = &reading{half: workerauth.Admits}
	}
	p.asks = room
	p.asks.keeps(len(f.Body))
	p.ctx, p.cancel = context.WithTimeout(s.ctx, callWindow)
	p.asks.goes(func(*request) { p.cancel() })
	s.calls[p] = true
	go s.post(p, b.opening, f.Header, &stream.Question{Body: f.Body, Went: func() { p.asks.goes(nil) }, Sent: p.asks.gone})
	return nil, false
}

// verified checks a call's header under the attempt's call key at the
// relay's clock, and that it names exactly what the relay holds: the
// frame's attempt, this runner, the assignment's boot and member; then that
// the body is the one it names. It answers the header's fields, or the
// reason it closes the channel.
func (s *relayState) verified(b *bound, f runnerwire.Frame) (macenvelope.Message, string) {
	v, err := workerauth.VerifyHostCallHeaderUnder(b.callKey, f.Header, time.Now().UnixMilli())
	switch {
	case errors.Is(err, workerauth.ErrUnknownVersion):
		return nil, "unknown_version"
	case errors.Is(err, workerauth.ErrOutsideWindow):
		return nil, "outside_window"
	case errors.Is(err, workerauth.ErrBadMAC):
		return nil, "bad_mac"
	case err != nil:
		return nil, "malformed"
	}
	for _, name := range attemptFields {
		if !sameField(v.Fields[name], b.attempt[name]) {
			return nil, "attempt_mismatch"
		}
	}
	switch {
	case v.Fields["runner"] != s.p.Runner:
		return nil, "runner_mismatch"
	case v.Fields["boot"] != b.boot:
		return nil, "boot_mismatch"
	case v.Fields["member"] != b.member:
		return nil, "member_mismatch"
	case workerauth.VerifyBody(v.BodyHash, f.Body) != nil:
		return nil, "bad_mac"
	}
	return v.Fields, ""
}

// checkedBody checks that the body is within the host API's bound
// (hostapi.MaxBodyBytes, Prima.HostAPI.max_body_bytes/0) before it is
// opened; that it opens as the frame's operation at this wire's version,
// nested no deeper than wirejson.MaxDepth and with no more values than CYFR
// reads (hostapi.MaxBodyValues); and that a push_deltas' text events are each within the attempt's max_request_size. It answers
// the call's args, or the reason it closes the channel.
func checkedBody(b *bound, fields macenvelope.Message, f runnerwire.Frame) (map[string]any, string) {
	// CYFR refuses a body past its bound, and the runner sends none: one is
	// neither opened nor read, so no runner's body holds more than its frame.
	if len(f.Body) > hostapi.MaxBodyBytes {
		return nil, "malformed_call"
	}
	plain, err := workerauth.OpenCall(b.sealKey, workerauth.Body, fields, string(f.Body))
	if err != nil {
		return nil, "malformed_call"
	}
	// A guest's document, its output among them, is checked where it lies, and not read.
	decoded, err := wirejson.Outline(plain, 2, callValues, hostapi.MaxBodyValues)
	if err != nil {
		return nil, "malformed_call"
	}
	op, args, err := workerwire.ReadRequestBody(hostCallbacks, decoded)
	if err != nil || op != f.Op {
		return nil, "malformed_call"
	}
	if op == "push_deltas" {
		long := false
		deltas, _ := args["deltas"].(wirejson.Unread)
		if len(deltas) > 0 && deltas[0] == '[' && !deltas.Each(1, deltaValues, func(d any) bool {
			delta, _ := d.(map[string]any)
			event, isText := delta["event"].(string)
			long = isText && uint64(len(event)) > b.limits.MaxRequestSize
			return !long
		}) {
			return nil, "malformed_call"
		}
		if long {
			return nil, "request_too_large"
		}
	}
	return args, ""
}

// asked is what an egress_pin asks a pin for, its purpose and its from,
// which the relay asks again with before it connects a fetch through the
// pin answered; nothing for any other call, or a request Prima would
// refuse.
func asked(op string, args map[string]any) *heldPin {
	if op != "egress_pin" || !pinned.ReadRequest(args) {
		return nil
	}
	purpose, _ := args["purpose"].(string)
	from, _ := args["from"].(string)
	return &heldPin{purpose: purpose, from: from}
}

// inTurn runs do while it is its turn to hand the runner a piece, and answers false
// where ctx ended before it was. Whoever has something of an answer for the runner
// takes it from where it comes and holds it in its turn alone, until the runner
// took it: so a relay holds one piece at a time, however many answers come and
// however long its runner takes. Nobody waits in its turn for what is to come.
func (s *relayState) inTurn(ctx context.Context, do func()) bool {
	select {
	case s.turn <- struct{}{}:
	case <-ctx.Done():
		return false
	}
	defer func() { <-s.turn }()
	do()
	return true
}

// errUntold is a piece that the runner never took: its call or fetch, or the relay,
// is over.
var errUntold = errors.New("runtime: nobody is left to take it")

// passes hands on the next left bytes of an answer of the home's as they come: each
// piece is taken in the relay's turn, once some of it is there, and hands has the
// relay write it, left being what comes after it.
func (s *relayState) passes(ctx context.Context, from *stream.Body, left uint64, hands func(piece []byte, left uint64) bool) error {
	for left > 0 {
		if err := from.Await(); err != nil {
			return err
		}
		err := ctx.Err()
		s.inTurn(ctx, func() {
			piece := make([]byte, min(left, runnerwire.MaxPieceBytes))
			n, ended := from.Read(piece)
			if left -= uint64(n); n == 0 {
				err = ended
			} else if !hands(piece[:n], left) {
				err = errUntold
			}
		})
		if err = cmp.Or(err, ctx.Err()); err != nil {
			return err
		}
	}
	return nil
}

// post asks the home for one call, by the call's own window, and hands its answer
// on as it comes (hands). Where none arrives, or not all of one, the runner is told
// so, a panic here among the reasons.
func (s *relayState) post(p *poster, o *Opening, header string, q *stream.Question) {
	defer p.cancel()
	whole := false
	defer func() {
		p.asks.gone()
		if r := recover(); r != nil {
			s.p.Log.Error("runner %s: a host call's poster failed; its answer is lost", s.p.Runner)
		}
		if !whole {
			s.hand(answerWord{p: p})
		}
	}()
	reply, err := o.Open(p.ctx, p.op, header, q)
	if err != nil {
		return
	}
	defer reply.Close()
	whole = s.hands(p, o.Home, reply)
}

// hands hands the runner the answer that reply is, and answers whether it did so
// whole. A refusal past the bound of any answer keeps its status, which is what it
// says; any other past its bound did not arrive.
func (s *relayState) hands(p *poster, home string, reply *stream.Reply) bool {
	if reply.Bytes == nil {
		return false
	}
	status, left := reply.Status, *reply.Bytes
	granted := status == http.StatusOK
	switch {
	case left == 0, !granted && left > hostapi.MaxAnswerBytes:
		return s.hand(answerWord{p: p, status: status})
	case left > hostapi.MaxAnswerBytes, granted && p.asked != nil && left > pinAnswer:
		return false
	case !granted:
		p.reads = nil
	}
	reads := p.reads
	defer reads.over()
	part := func(n uint64) bool {
		left -= n
		return s.passes(p.ctx, reply.Body, n, func(piece []byte, more uint64) bool {
			if reads != nil {
				reads.take(piece, left+more)
			}
			w := answerWord{p: p, status: status, piece: piece, left: left + more}
			status = 0
			return s.hand(w)
		}) == nil
	}
	if reads != nil && left > pinAnswer {
		if !part(pinAnswer) {
			return false
		}
		if reads.goesOn() {
			// More than every call may keep has room of what its home's runs ask, and gives
			// way as that does, whether or not the runner takes what it was handed: the
			// call then has no answer.
			room, ok := s.p.Shared.asks.take(p.ctx, home, admitsHold, func(*request) {
				if !reads.gives() {
					p.cancel()
				}
			})
			if !ok {
				return false
			}
			reads.has(room)
		}
	}
	return part(left)
}

// reading is what the relay reads of an answer as it passes on to the runner, still
// sealed: all of a pin's, or what admits a child, which is a sealed document of its
// own before the rest (workerauth.Admits).
type reading struct {
	half workerauth.Direction

	mu   sync.Mutex
	text []byte
	// found is that all of it came, or that no more of it is wanted, and room what it has
	// where it is long, until it was read.
	found bool
	room  *request
}

// goesOn is whether more of it is to come.
func (r *reading) goesOn() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return !r.found
}

// has gives it its room.
func (r *reading) has(room *request) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.room = room
}

// whole is all of it, once, or nil.
func (r *reading) whole() []byte {
	if r == nil {
		return nil
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if !r.found {
		return nil
	}
	text := r.text
	r.text = nil
	return text
}

// over is that it was read, or never will be: it holds nothing, and its room is given back.
func (r *reading) over() {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.text, r.found = nil, true
	r.room.gone()
}

// gives gives its room back to what waits for it, and answers whether all of it had come:
// then it is there to be read still, and the call goes on. Else it never will be.
func (r *reading) gives() (whole bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if whole = r.found; !whole {
		r.text, r.found = nil, true
	}
	r.room.gone()
	return whole
}

// maxAdmits is more than what admits a child spans, sealed, for all that a manifest
// can name (crates/opus/tests/opus/host/children.rs holds a home to it).
const maxAdmits = 96 << 10

// admitsHold is what such a document holds at the most, its text and what is read of it.
const admitsHold = 2 * maxAdmits

// take takes the next piece of the answer, which left more comes after.
func (r *reading) take(piece []byte, left uint64) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.found {
		return
	}
	r.room.goes(nil)
	if at := bytes.IndexByte(piece, workerauth.AdmissionDot); at >= 0 && r.half == workerauth.Admits {
		piece, r.found = piece[:at], true
	}
	if r.text = append(r.text, piece...); len(r.text) > maxAdmits || left == 0 && !r.found && r.half == workerauth.Admits {
		// It admits nobody.
		r.text, r.found = nil, true
		r.room.gone()
	}
	r.found = r.found || left == 0
}

// says is what the answer to p grants, as text has it, or nil for one that refuses, or
// that was not sealed for the call.
func (s *relayState) says(p *poster, text []byte) any {
	plain, err := workerauth.OpenCall(s.attempts[p.attempt].sealKey, p.reads.half, p.fields, string(text))
	if err != nil {
		return nil
	}
	decoded, err := wirejson.ReadWithin(plain, hostapi.MaxValues)
	if err != nil {
		return nil
	}
	if reading, value, _, _ := workerwire.ReadAnswer(decoded); reading == workerwire.Answered {
		return value
	}
	return nil
}

// hand has the relay write one word of an answer, and answers whether the runner
// took it: not where the relay is over.
func (s *relayState) hand(w answerWord) bool {
	w.written = make(chan struct{})
	s.r.in.Put(relayIn{answered: &w})
	select {
	case <-w.written:
		return true
	case <-s.ctx.Done():
		return false
	}
}

// answer writes one piece of a posted call's answer to the runner, or that none
// arrives. What the relay reads of one it has read before the runner has all of it.
func (s *relayState) answer(w *answerWord) (error, bool) {
	if !s.calls[w.p] {
		close(w.written)
		return nil, false
	}
	if w.left == 0 {
		delete(s.calls, w.p)
	}
	if text := w.p.reads.whole(); len(text) > 0 {
		s.p.Shared.reading(func() {
			if said := s.says(w.p, text); w.p.asked != nil {
				s.pinned(w.p, said)
			} else {
				s.admitted(w.p, said)
			}
		})
		w.p.reads.over()
	}
	return s.send(runnerwire.Frame{Kind: runnerwire.KindHostAnswer, Attempt: w.p.attempt, Re: w.p.re,
		Status: w.status, Left: w.left, Body: w.piece}, w.written)
}

// pinned keeps the pin an egress_pin answer grants the attempt, with what
// it was asked with.
func (s *relayState) pinned(p *poster, said any) {
	if pin, ok := pinned.Read(said); ok {
		s.attempts[p.attempt].remember(heldPin{pin: pin, purpose: p.asked.purpose, from: p.asked.from})
	}
}

// admitted carries the child an admit_child answer admits: its keys open
// under its parent's seal key, as the runner opens them, and it is its
// parent's: on this service and boot, and of the same opening.
func (s *relayState) admitted(p *poster, said any) {
	parent := s.attempts[p.attempt]
	answer, isObject := said.(map[string]any)
	if !isObject {
		return
	}
	token, _ := answer["assignment"].(string)
	sealed, _ := answer["attempt_keys"].(string)
	child, err := assignment.Read(token)
	if err != nil {
		return
	}
	keys, err := workerauth.OpenAttemptKeys(parent.sealKey, sealed)
	if err != nil {
		return
	}
	if child.Service != parent.attempt["service"] || keys.Attempt["service"] != parent.attempt["service"] ||
		child.Boot != parent.boot {
		return
	}
	b, ok := boundOf(child, keys, parent.opening)
	if !ok {
		return
	}
	if s.channel.Admit(child.Attempt) == nil {
		s.attempts[child.Attempt] = b
	}
}

// send encodes one frame for the runner and has it written, which written, where
// there is one, closes after; a frame that does not encode ends the relay.
func (s *relayState) send(f runnerwire.Frame, written chan struct{}) (error, bool) {
	data, err := s.channel.Encode(f)
	if err != nil {
		return s.writeFailed(err)
	}
	s.put(data, written)
	return nil, false
}

// put has one encoded frame written.
func (s *relayState) put(data []byte, written chan struct{}) {
	s.ahead++
	s.out.Put(outgoing{frame: data, written: written})
}

// close closes the channel: the runner hears why, the stream ends, and the relay
// ends, once the runner took that or had the time a write has.
func (s *relayState) close(code string) (error, bool) {
	s.p.Log.Warn("runner %s's relay closed: %s", s.p.Runner, code)
	if s.root != "" {
		if data, err := s.channel.Encode(runnerwire.Frame{Kind: runnerwire.KindClose, Attempt: s.root, Reason: code}); err == nil {
			s.put(data, nil)
		}
	}
	s.out.Put(outgoing{})
	s.flush()
	return errors.New("closed: " + code), true
}

// flush waits until all there is was written, for keeperclient.WriteBound at most,
// and takes meanwhile what the runner sends, unread.
func (s *relayState) flush() {
	bound := time.NewTimer(keeperclient.WriteBound)
	defer bound.Stop()
	for {
		select {
		case <-s.flushed:
			return
		case <-bound.C:
			return
		case <-s.r.in.C():
			ends := false
			for _, in := range s.r.in.Take() {
				in.room.gone()
				ends = ends || in.stop || in.ended
				if in.data != nil {
					s.p.Spawn.Taken()
				}
			}
			if ends {
				return
			}
		}
	}
}
