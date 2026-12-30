// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	goruntime "runtime"
	"sync"
	"time"

	"github.com/cyfr/locus/keeper/internal/count"
	"github.com/cyfr/locus/keeper/internal/frame"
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

// RelayOptions are what a runner's relay asks with: the count of the admissions
// that the runtime reads whole.
type RelayOptions struct {
	Count *count.Count
}

// RelayParams start one runner's relay.
type RelayParams struct {
	Options RelayOptions
	Runner  string
	Spawn   Spawn
	Log     Logger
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
)

// relay is the service's end of one runner's relay: the only path a runner,
// which has no network of its own, has to its home. One goroutine
// holds its state; its handle hands it what the keeper carries on the relay
// stream (deliver), the stream's end (ended), each assignment (bind) and its
// own end (stop). It writes back through the keeper itself.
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
// that comes for it (inTurn). So a runner that takes nothing has one piece held
// for it, for as long as it lives, and no other runner waits for that.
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
}

// answerWord is one piece of a poster's answer, or with neither a status nor a
// piece that none arrived or no more of it does. whole is all of an answer that the
// relay reads before the runner does, with its first piece. written closes once the
// relay has written it.
type answerWord struct {
	p       *poster
	status  int
	piece   []byte
	left    uint64
	whole   []byte
	written chan struct{}
}

type relayState struct {
	r   *relay
	p   RelayParams
	ctx context.Context

	channel  *runnerwire.Channel
	root     string
	buffer   []byte
	attempts map[string]*bound
	calls    map[*poster]bool
	fetches  map[uint64]*fetch
	workers  sync.WaitGroup
	// turn is whose turn it is to hand the runner a piece (inTurn).
	turn chan struct{}
}

func startRelay(p RelayParams) *relay {
	r := &relay{in: newMailbox[relayIn](), done: make(chan struct{})}
	ctx, cancel := context.WithCancel(context.Background())
	s := &relayState{r: r, p: p, ctx: ctx, attempts: map[string]*bound{}, calls: map[*poster]bool{},
		fetches: map[uint64]*fetch{}, turn: make(chan struct{}, 1)}
	go s.run(cancel)
	return r
}

func (r *relay) deliver(data []byte) { r.in.Put(relayIn{data: data}) }
func (r *relay) ended()              { r.in.Put(relayIn{ended: true}) }
func (r *relay) stop()               { r.in.Put(relayIn{stop: true}) }

// bind binds the relay to b's attempt, before its assign is written:
// errMalformed for an assignment the keys do not name, errBusy while the
// last subtree's calls or fetches are open, errRelayClosed once it ended.
func (r *relay) bind(b *binding) error {
	reply := make(chan error, 1)
	r.in.Put(relayIn{bind: b, reply: reply})
	select {
	case err := <-reply:
		return err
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
func (s *relayState) run(cancel context.CancelFunc) {
	defer close(s.r.done)
	defer s.workers.Wait()
	defer cancel()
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
		for _, in := range s.r.in.Take() {
			if err, end := s.handle(in); end {
				s.r.cause = err
				return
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
		in.reply <- s.bindTo(in.bind)
	case in.answered != nil:
		return s.answer(in.answered)
	case in.fetch != nil:
		return s.onFetchWord(in.fetch)
	case in.fetchDeadline != nil:
		return s.onFetchDeadline(*in.fetchDeadline)
	case in.data != nil:
		s.p.Spawn.Taken()
		return s.readIn(in.data)
	}
	return nil, false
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

// readIn reads what the runner wrote, and answers whether the relay ends.
func (s *relayState) readIn(data []byte) (error, bool) {
	if s.channel == nil {
		// Nothing is assigned: a runner that speaks first is not one the
		// service runs.
		s.p.Log.Warn("runner %s wrote on its relay before its assignment", s.p.Runner)
		return errors.New("closed: unbound"), true
	}
	s.buffer = append(s.buffer, data...)
	frames, rest, err := s.channel.Decode(s.buffer)
	s.buffer = append([]byte(nil), rest...)
	for _, f := range frames {
		if err, end := s.onFrame(f); end {
			return err, true
		}
	}
	if err != nil {
		code := string(runnerwire.Malformed)
		var refusal *runnerwire.Refusal
		if errors.As(err, &refusal) {
			if c, ok := runnerwire.CloseCode(*refusal); ok {
				code = c
			}
		}
		return s.close(code)
	}
	return nil, false
}

// onFrame handles one of the runner's frames.
func (s *relayState) onFrame(f runnerwire.Frame) (error, bool) {
	switch f.Kind {
	case runnerwire.KindHostCall:
		return s.hostCall(f)
	case runnerwire.KindFetch:
		return s.fetchFrame(f)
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
func (s *relayState) hostCall(f runnerwire.Frame) (error, bool) {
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
		args, reason = checkedBody(b, fields, f)
	}
	if reason != "" {
		return s.close(reason)
	}
	p := &poster{re: f.Seq, attempt: f.Attempt, op: f.Op, fields: fields, asked: asked(f.Op, args)}
	s.calls[p] = true
	go s.post(p, b.opening, f.Header, f.Body)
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
// nested no deeper than runnerwire.MaxCallDepth; and that a push_deltas'
// text events are each within the attempt's max_request_size. It answers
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
	// A guest's document, its output among them, travels inside the body,
	// which nests past a document's own bound by the call's envelope.
	decoded, err := wirejson.ReadTo(plain, runnerwire.MaxCallDepth)
	if err != nil {
		return nil, "malformed_call"
	}
	op, args, err := workerwire.ReadRequestBody(hostCallbacks, decoded)
	if err != nil || op != f.Op {
		return nil, "malformed_call"
	}
	if op == "push_deltas" {
		if deltas, ok := args["deltas"].([]any); ok {
			for _, d := range deltas {
				delta, _ := d.(map[string]any)
				if event, isText := delta["event"].(string); isText && uint64(len(event)) > b.limits.MaxRequestSize {
					return nil, "request_too_large"
				}
			}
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
// however long its runner takes. Nobody waits in its turn for what is to come: what
// the runner has to have whole is whole before.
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

// longestAdmission is the longest answer to an admit_child: the child's call at a
// host call's bound, and beside it what admits it.
const longestAdmission = hostapi.MaxBodyBytes + 64<<10

// post asks the home for one call, by the call's own window, and hands its answer
// on as it comes (hands). Where none arrives, or not all of one, the runner is told
// so, a panic here among the reasons.
func (s *relayState) post(p *poster, o *Opening, header string, body []byte) {
	whole := false
	defer func() {
		if r := recover(); r != nil {
			s.p.Log.Error("runner %s: a host call's poster failed; its answer is lost", s.p.Runner)
		}
		if !whole {
			s.hand(answerWord{p: p})
		}
	}()
	ctx, cancel := context.WithTimeout(s.ctx, callWindow)
	defer cancel()
	reply, err := o.Open(ctx, p.op, header, body)
	if err != nil {
		return
	}
	defer reply.Close()
	whole = s.hands(ctx, p, o, reply)
}

// hands hands the runner the answer that reply is, and answers whether it did so
// whole. A refusal past the bound of any answer keeps its status, which is what it
// says; any other past its bound did not arrive.
func (s *relayState) hands(ctx context.Context, p *poster, o *Opening, reply *stream.Reply) bool {
	if reply.Bytes == nil {
		return false
	}
	w := answerWord{p: p, status: reply.Status, left: *reply.Bytes}
	granted := reply.Status == http.StatusOK
	switch {
	case w.left == 0:
		return s.hand(w)
	case !granted && w.left > hostapi.MaxAnswerBytes:
		w.left = 0
		return s.hand(w)
	case granted && p.op == "admit_child":
		return w.left <= longestAdmission && s.admission(ctx, w, o, reply.Body)
	case granted && p.asked != nil:
		return w.left <= pinAnswer && s.pin(ctx, w, reply.Body)
	}
	return w.left <= hostapi.MaxAnswerBytes && s.pieces(ctx, w, reply.Body, reply.Body.Await)
}

// pieces hands on what is left of an answer as it comes, w its first word: each
// piece is taken from from in the relay's turn, once comes says that some of it is
// there.
func (s *relayState) pieces(ctx context.Context, w answerWord, from io.Reader, comes func() error) bool {
	for w.left > 0 {
		if comes() != nil {
			return false
		}
		handed := false
		s.inTurn(ctx, func() {
			piece := make([]byte, min(w.left, runnerwire.MaxPieceBytes))
			n, _ := from.Read(piece)
			w.piece, w.left = piece[:n], w.left-uint64(n)
			handed = n > 0 && s.hand(w)
		})
		if !handed {
			return false
		}
		w = answerWord{p: w.p, left: w.left}
	}
	return true
}

// pin hands on an answer that may grant a pin, which the relay reads before the
// runner has it.
func (s *relayState) pin(ctx context.Context, w answerWord, body *stream.Body) (handed bool) {
	w.piece, w.left = make([]byte, w.left), 0
	if _, err := io.ReadFull(body, w.piece); err != nil {
		return false
	}
	w.whole = w.piece
	s.inTurn(ctx, func() { handed = s.hand(w) })
	return handed
}

// admission hands on a child's admission, which the relay reads whole before the
// runner has any of it, so that the child's first frame finds it here. It has its
// room of the count, within its home's share, until the runner has all of it.
func (s *relayState) admission(ctx context.Context, w answerWord, o *Opening, body *stream.Body) bool {
	frames := int(w.left/runnerwire.MaxPieceBytes) + 1
	g, ok := s.p.Options.Count.AskOf(ctx, o.Home, int64(runnerwire.Held(int(w.left), frames)))
	if !ok {
		return false
	}
	defer g.Return()
	w.whole = make([]byte, w.left)
	if _, err := io.ReadFull(body, w.whole); err != nil {
		return false
	}
	return s.pieces(ctx, w, bytes.NewReader(w.whole), func() error { return nil })
}

// hand has the relay write one word of an answer, and answers whether it did: not
// where the relay is over.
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
// arrives, what the relay itself reads of it first.
func (s *relayState) answer(w *answerWord) (error, bool) {
	defer close(w.written)
	if !s.calls[w.p] {
		return nil, false
	}
	if w.left == 0 {
		delete(s.calls, w.p)
	}
	switch {
	case w.whole == nil:
	case w.p.op == "admit_child":
		s.admitted(w.p, w.whole)
	default:
		s.pinned(w.p, w.whole)
	}
	return s.send(runnerwire.Frame{Kind: runnerwire.KindHostAnswer, Attempt: w.p.attempt, Re: w.p.re,
		Status: w.status, Left: w.left, Body: w.piece})
}

// pinned keeps the pin an egress_pin answer grants the attempt, with what
// it was asked with.
func (s *relayState) pinned(p *poster, body []byte) {
	b := s.attempts[p.attempt]
	plain, err := workerauth.OpenCall(b.sealKey, workerauth.Answer, p.fields, string(body))
	if err != nil {
		return
	}
	decoded, err := wirejson.Read(plain)
	if err != nil {
		return
	}
	reading, value, _, _ := workerwire.ReadAnswer(decoded)
	if reading != workerwire.Answered {
		return
	}
	pin, ok := pinned.Read(value)
	if !ok {
		return
	}
	b.remember(heldPin{pin: pin, purpose: p.asked.purpose, from: p.asked.from})
}

// admitted carries the child an admit_child answer admits: its keys open
// under its parent's seal key, as the runner opens them, and it is its
// parent's: on this service and boot, and of the same opening.
func (s *relayState) admitted(p *poster, body []byte) {
	parent := s.attempts[p.attempt]
	plain, err := workerauth.OpenCall(parent.sealKey, workerauth.Answer, p.fields, string(body))
	if err != nil {
		return
	}
	decoded, err := wirejson.Read(plain)
	if err != nil {
		return
	}
	reading, value, _, _ := workerwire.ReadAnswer(decoded)
	answer, isObject := value.(map[string]any)
	if reading != workerwire.Answered || !isObject {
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

// send encodes and writes one frame to the runner; a frame that does not
// encode or a write that fails ends the relay.
func (s *relayState) send(f runnerwire.Frame) (error, bool) {
	data, err := s.channel.Encode(f)
	if err != nil {
		return s.writeFailed(err)
	}
	return s.write(data)
}

// write writes one encoded frame to the runner, for as long as that takes: a write
// that fails ends the relay.
func (s *relayState) write(data []byte) (error, bool) {
	if err := s.p.Spawn.Write(context.Background(), frame.StreamRelay, data); err != nil {
		s.p.Log.Warn("runner %s's relay failed: a write failed", s.p.Runner)
		return errors.New("closed: write_failed"), true
	}
	return nil, false
}

// close closes the channel: the runner hears why, the stream ends, and the
// relay ends.
func (s *relayState) close(code string) (error, bool) {
	s.p.Log.Warn("runner %s's relay closed: %s", s.p.Runner, code)
	if s.root != "" {
		if data, err := s.channel.Encode(runnerwire.Frame{Kind: runnerwire.KindClose, Attempt: s.root, Reason: code}); err == nil {
			_ = s.p.Spawn.Write(context.Background(), frame.StreamRelay, data)
		}
	}
	s.p.Spawn.CloseRelay()
	return errors.New("closed: " + code), true
}
