// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runtime

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/runtime/runtimetest"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// relayEnd is a runner's end of its relay as a test plays it: the service's
// writes arrive here, decoded by a runner-side channel of the same attempt.
type relayEnd struct {
	t       *testing.T
	channel *runnerwire.Channel

	mu      sync.Mutex
	written []byte
	closed  bool
	wake    chan struct{}
	// sent is the seq of the runner's next frame.
	sent uint64
	// gateAt, when not 0, holds the write it counts down to until gate
	// closes, its bytes handed to gated as it is held: a write the relay is
	// in.
	gateAt int
	gate   chan struct{}
	gated  chan []byte
	// bodies are what is left of the fetches' bodies, by seq, whose next piece goes as
	// the service's asking for it is read.
	bodies map[uint64][]byte
	send   func(runnerwire.Frame)
}

// holdWrite holds the relay's k-th write from now, 1 its next, answering
// the bytes it holds once it is held, and the release.
func (e *relayEnd) holdWrite(k int) (<-chan []byte, func()) {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.gateAt, e.gate, e.gated = k, make(chan struct{}), make(chan []byte, 1)
	gate := e.gate
	var once sync.Once
	return e.gated, func() { once.Do(func() { close(gate) }) }
}

func (e *relayEnd) Next(context.Context) (keeperclient.Event, error) {
	return keeperclient.Event{}, keeperclient.ErrSpawnDone
}
func (e *relayEnd) Taken()        {}
func (e *relayEnd) Release(int64) {}
func (e *relayEnd) Write(ctx context.Context, stream byte, data []byte) error {
	if stream != frame.StreamRelay {
		e.t.Errorf("the relay wrote on stream %d", stream)
	}
	e.mu.Lock()
	if e.gateAt > 0 {
		e.gateAt--
		if e.gateAt == 0 {
			gate, gated := e.gate, e.gated
			e.mu.Unlock()
			gated <- append([]byte(nil), data...)
			select {
			case <-gate:
			case <-ctx.Done():
				return ctx.Err()
			}
			e.mu.Lock()
		}
	}
	defer e.mu.Unlock()
	if e.closed {
		return keeperclient.ErrRelayClosed
	}
	e.written = append(e.written, data...)
	select {
	case e.wake <- struct{}{}:
	default:
	}
	return nil
}
func (e *relayEnd) CloseRelay() {
	e.mu.Lock()
	e.closed = true
	e.mu.Unlock()
	select {
	case e.wake <- struct{}{}:
	default:
	}
}

// frames are the service's frames the runner's end has read so far.
func (e *relayEnd) frames() []runnerwire.Frame {
	e.mu.Lock()
	defer e.mu.Unlock()
	frames, rest, err := e.channel.Decode(e.written)
	if err != nil {
		e.t.Fatalf("the runner's end refused what the service wrote: %v", err)
	}
	e.written = rest
	for _, f := range frames {
		if f.Kind == runnerwire.KindFetchMore {
			body := e.bodies[f.Re]
			n := min(len(body), runnerwire.MaxPieceBytes)
			e.bodies[f.Re] = body[n:]
			e.send(runnerwire.Frame{Kind: runnerwire.KindFetchBody, Attempt: f.Attempt, Re: f.Re, Left: uint64(len(body) - n), Body: body[:n]})
		}
	}
	return slices.DeleteFunc(frames, func(f runnerwire.Frame) bool { return f.Kind == runnerwire.KindFetchMore })
}

// relayRig is a relay bound to an attempt minted on a scripted host.
type relayRig struct {
	t       *testing.T
	host    *runtimetest.Host
	log     *testLog
	relay   *relay
	end     *relayEnd
	attempt runtimetest.Attempt
	seen    []runnerwire.Frame
	// asks is the last number a guarded call of the rig's took, as the
	// runner's per-run ask counter gives one.
	asks uint64
}

const relayRunner = "runner_relay_test"

// service is what the relays of every rig share, as those of one service do.
var service = NewShared()

func newRelayRig(t *testing.T, options ...func(*runtimetest.AttemptOptions)) *relayRig {
	t.Helper()
	return relayOn(t, runtimetest.Start(t), options...)
}

// relayOn is a relay rig on host.
func relayOn(t *testing.T, host *runtimetest.Host, options ...func(*runtimetest.AttemptOptions)) *relayRig {
	t.Helper()
	o := runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: []byte("reagent")}
	for _, option := range options {
		option(&o)
	}
	a := host.Attempt(o)
	channel, err := runnerwire.NewChannel(runnerwire.Runner, a.Assignment.Attempt)
	if err != nil {
		t.Fatal(err)
	}
	end := &relayEnd{t: t, channel: channel, wake: make(chan struct{}, 1)}
	r := &relayRig{t: t, host: host, log: &testLog{}, end: end, attempt: a}
	r.relay = startRelay(RelayParams{Shared: service, Runner: relayRunner, Spawn: end, Log: r.log})
	end.bodies, end.send = map[uint64][]byte{}, func(f runnerwire.Frame) { r.frame(f) }
	t.Cleanup(func() { r.relay.stop(); <-r.relay.done })
	if err := r.relay.bind(&binding{assignment: a.Assignment, keys: a.Keys, opening: openingOf(t, host)}, keeperclient.WriteBound); err != nil {
		t.Fatalf("the relay's bind: %v", err)
	}
	return r
}

// call is one host call as a runner makes it, or as a case bends it.
type call struct {
	op, frameOp, header string
	args                any
	plaintext           []byte
	fields, sealFields  map[string]any
	tsMs                int64
	callKey, sealKey    macenvelope.Key
	otherBodyHash       bool
}

// fields are a call's header fields: the attempt's, the service's boot and
// runner, the assignment's member, a fresh nonce and the relay's clock,
// with over laid over them.
func (r *relayRig) fieldsOf(tsMs int64, over map[string]any) macenvelope.Message {
	f := macenvelope.Message{}
	for k, v := range r.attempt.Keys.Attempt {
		f[k] = v
	}
	f["boot"] = testBoot
	f["runner"] = relayRunner
	f["member"] = r.host.Member
	f["ts"] = uint64(time.Now().UnixMilli() + tsMs)
	f["nonce"] = fmt.Sprintf("n_%d", time.Now().UnixNano())
	for k, v := range over {
		if n, ok := v.(float64); ok {
			v = uint64(n)
		}
		f[k] = v
	}
	return f
}

// send writes c as the runner would, signed and sealed under the attempt's
// keys unless c names others.
func (r *relayRig) send(c call) {
	r.t.Helper()
	r.sendCall(c)
}

// sendCall sends c and answers its seq and its header's fields.
func (r *relayRig) sendCall(c call) (uint64, macenvelope.Message) {
	r.t.Helper()
	callKey, sealKey := r.attempt.Keys.Call, r.attempt.Keys.Seal
	if !c.callKey.Zero() {
		callKey = c.callKey
	}
	if !c.sealKey.Zero() {
		sealKey = c.sealKey
	}
	fields := r.fieldsOf(c.tsMs, c.fields)
	sealFields := macenvelope.Message{}
	for k, v := range fields {
		sealFields[k] = v
	}
	for k, v := range c.sealFields {
		sealFields[k] = v
	}
	plain := c.plaintext
	if plain == nil {
		args := c.args
		if args == nil {
			args = map[string]any{"attempts": []any{}}
		}
		body, err := wirejson.Write(workerwire.RequestBody(c.op, args))
		if err != nil {
			r.t.Fatal(err)
		}
		plain = body
	}
	sealed, err := workerauth.SealCall(sealKey, workerauth.Body, sealFields, plain)
	if err != nil {
		r.t.Fatal(err)
	}
	named := sealed
	if c.otherBodyHash {
		named, _ = workerauth.SealCall(sealKey, workerauth.Body, sealFields, plain)
	}
	header := c.header
	if header == "" {
		header, err = workerauth.HostCallHeader(callKey, fields, []byte(named))
		if err != nil {
			r.t.Fatal(err)
		}
	}
	op := c.op
	if c.frameOp != "" {
		op = c.frameOp
	}
	seq := r.frame(runnerwire.Frame{Kind: runnerwire.KindHostCall, Attempt: r.attempt.Assignment.Attempt,
		Op: op, Header: header, Body: []byte(sealed)})
	return seq, fields
}

// frame sends f as the runner's next frame, and answers its seq.
func (r *relayRig) frame(f runnerwire.Frame) uint64 {
	r.t.Helper()
	data, err := r.end.channel.Encode(f)
	if err != nil {
		r.t.Fatalf("the runner's end refused to send %v: %v", f, err)
	}
	seq := r.end.sent
	r.end.sent++
	r.relay.deliver(data)
	return seq
}

// until waits for the service's frame that pred takes, keeping the others.
func (r *relayRig) until(what string, pred func(runnerwire.Frame) bool) runnerwire.Frame {
	r.t.Helper()
	deadline := time.After(bounded)
	for {
		r.seen = append(r.seen, r.end.frames()...)
		for i, f := range r.seen {
			if pred(f) {
				r.seen = append(r.seen[:i:i], r.seen[i+1:]...)
				return f
			}
		}
		select {
		case <-r.end.wake:
		case <-r.relay.done:
			r.seen = append(r.seen, r.end.frames()...)
			for i, f := range r.seen {
				if pred(f) {
					r.seen = append(r.seen[:i:i], r.seen[i+1:]...)
					return f
				}
			}
			r.t.Fatalf("the relay ended (%v) before %s; it wrote %v", r.relay.cause, what, r.seen)
		case <-deadline:
			r.t.Fatalf("no %s within %v; the service wrote %v", what, bounded, r.seen)
		}
	}
}

func isClose(f runnerwire.Frame) bool { return f.Kind == runnerwire.KindClose }

func answerTo(seq uint64) func(runnerwire.Frame) bool {
	return func(f runnerwire.Frame) bool { return f.Kind == runnerwire.KindHostAnswer && f.Re == seq }
}

// Every case of runner_relay.json's call_checks, in the order the relay
// decides them: each closes the channel with its reason, nothing of the
// call posted, or is posted to CYFR as it came, each time it is sent, and
// CYFR's answer handed to the runner.
func TestEveryRunnersCallIsCheckedAsTheVectorsSay(t *testing.T) {
	var top struct {
		CallChecks struct {
			MaxRequestSize uint64          `json:"max_request_size"`
			Cases          json.RawMessage `json:"cases"`
		} `json:"call_checks"`
	}
	vector(t, "runner_relay.json", &top)
	cases := wiretest.Cases(t, top.CallChecks.Cases, 44)
	for i, raw := range cases {
		var c struct {
			Why        string          `json:"why"`
			Relay      bool            `json:"relay"`
			Op         string          `json:"op"`
			Args       json.RawMessage `json:"args"`
			Reason     *string         `json:"reason"`
			FrameOp    string          `json:"frame_op"`
			CallKey    string          `json:"call_key"`
			SealKey    string          `json:"seal_key"`
			BodyHash   string          `json:"body_hash"`
			Fields     map[string]any  `json:"fields"`
			SealFields map[string]any  `json:"seal_fields"`
			TsMs       int64           `json:"ts_ms"`
			Header     string          `json:"header"`
			Plaintext  *string         `json:"plaintext"`
			Unanswered int             `json:"unanswered"`
			Sent       int             `json:"sent"`
		}
		if err := json.Unmarshal(raw, &c); err != nil {
			t.Fatal(err)
		}
		t.Run(fmt.Sprintf("%02d %s", i, c.Why), func(t *testing.T) {
			r := newRelayRig(t, func(o *runtimetest.AttemptOptions) { o.MaxRequestSize = top.CallChecks.MaxRequestSize })
			held := make(chan struct{})
			defer close(held)
			posted := 0
			var mu sync.Mutex
			r.host.Script("renew", func(map[string]any, runtimetest.Call) runtimetest.Answer {
				mu.Lock()
				defer mu.Unlock()
				posted++
				if posted <= c.Unanswered {
					return runtimetest.Hold(held, runtimetest.Ok(map[string]any{}))
				}
				return runtimetest.Ok(map[string]any{})
			})
			for range c.Unanswered {
				r.send(call{op: "renew"})
			}
			waitFor(t, func() bool { return len(r.host.Requests("renew")) == c.Unanswered })
			before := len(r.host.Requests(""))
			var args any
			if len(c.Args) > 0 && string(c.Args) != "null" {
				read, err := wirejson.Read(c.Args)
				if err != nil {
					t.Fatal(err)
				}
				args = read
			}
			bent := call{op: c.Op, frameOp: c.FrameOp, header: c.Header, args: args, fields: c.Fields,
				sealFields: c.SealFields, tsMs: c.TsMs, otherBodyHash: c.BodyHash == "other"}
			if c.Plaintext != nil {
				bent.plaintext = []byte(*c.Plaintext)
			}
			if c.CallKey == "other" {
				bent.callKey = otherKey(t)
			}
			if c.SealKey == "other" {
				bent.sealKey = otherKey(t)
			}
			sent := max(c.Sent, 1)
			for range sent {
				r.send(bent)
			}
			if c.Reason != nil {
				closed := r.until("the channel's close", isClose)
				if closed.Reason != *c.Reason {
					t.Fatalf("closed for %q; the vector says %q", closed.Reason, *c.Reason)
				}
				<-r.relay.done
				if r.relay.cause == nil || !r.end.closed {
					t.Fatalf("the relay ended %v, its stream closed %v", r.relay.cause, r.end.closed)
				}
				if got := len(r.host.Requests("")); got != before {
					t.Fatalf("CYFR saw %d calls of the refused one", got-before)
				}
				return
			}
			first := uint64(c.Unanswered)
			for s := range uint64(sent) {
				answered := r.until("the call's answer", answerTo(first+s))
				if answered.Status != 200 {
					t.Fatalf("the call was answered %d", answered.Status)
				}
			}
			if got := len(r.host.Requests(c.Op)) - c.Unanswered*boolInt(c.Op == "renew"); got != sent {
				t.Fatalf("CYFR saw the call %d times; it was sent %d", got, sent)
			}
		})
	}
}

func boolInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

func otherKey(t *testing.T) macenvelope.Key {
	k, ok := macenvelope.KeyFromBytes([]byte(strings.Repeat("k", 32)))
	if !ok {
		t.Fatal("no key")
	}
	return k
}

// Neither of the service's reports is an operation a runner may ask
// through its relay: a host call naming one is refused as the codec
// refuses it, and nothing of it reaches CYFR.
func TestNeitherReportIsAnOperationOfTheRelay(t *testing.T) {
	for _, op := range []string{"runner_exited", "report_events"} {
		for _, allowed := range runnerwire.Ops() {
			if allowed == op {
				t.Fatalf("%s is an operation of the relay", op)
			}
		}
		t.Run(op, func(t *testing.T) {
			r := newRelayRig(t)
			body := fmt.Sprintf(`{"v":%d,"attempt":%q,"seq":0,"kind":"host_call","op":%q,"header":"h","body":""}`, runnerwire.RelayVersion,
				r.attempt.Assignment.Attempt, op)
			frame := append([]byte{0, 0, 0, byte(len(body))}, body...)
			r.relay.deliver(frame)
			r.until("the channel's close", isClose)
			<-r.relay.done
			if len(r.host.Requests("")) != 0 {
				t.Fatal("a report reached CYFR through the relay")
			}
		})
	}
}

// A runner's secret_get crosses the relay as any host call: posted to CYFR
// under its number, naming whom the secret is to be sealed to, as the runner
// sealed it; and CYFR's answer, that secret as it was sealed to the runner's own
// key or a guest error, handed back to the runner as CYFR sealed it.
func TestASecretGetCrossesTheRelayAsAnyHostCall(t *testing.T) {
	r := newRelayRig(t)
	recipient := map[string]any{"public_key": "a-key", "signature": "a-word"}
	for _, c := range []struct {
		field  string
		answer runtimetest.Answer
		heard  string
	}{
		{"api_key", runtimetest.Ok(map[string]any{"ciphertext": "sealed", "enc": "a-key"}), `{"v":5,"ok":{"ciphertext":"sealed","enc":"a-key"}}`},
		{"other", runtimetest.Refuse("guest_error", map[string]any{"type": "secret_denied", "message": "other"}),
			`{"v":5,"error":"guest_error","message":"other","type":"secret_denied"}`},
	} {
		r.host.Answer("secret_get", c.answer)
		number := r.ask()
		seq, fields := r.sendCall(call{op: "secret_get",
			args: map[string]any{"ask_no": wirejson.Number(strconv.FormatUint(number, 10)), "field": c.field, "recipient": recipient}})
		answer := r.until("the secret_get's answer", answerTo(seq))
		plain, err := workerauth.OpenCall(r.attempt.Keys.Seal, workerauth.Answer, fields, string(answer.Body))
		if answer.Status != 200 || err != nil || string(plain) != c.heard {
			t.Fatalf("%s: the runner heard %d %q", c.field, answer.Status, plain)
		}
		posted := r.host.Requests("secret_get")
		want := `{"v":5,"op":"secret_get","args":{"ask_no":` + strconv.FormatUint(number, 10) + `,"field":"` + c.field +
			`","recipient":{"public_key":"a-key","signature":"a-word"}}}`
		if string(posted[len(posted)-1].Plain) != want {
			t.Fatalf("%s: CYFR opened %s", c.field, posted[len(posted)-1].Plain)
		}
	}
}

// A poster holds its answer's grant until the relay has written the
// answer, and gives it back then; one whose relay ends before it is
// written gives it back too.
func TestAPostersGrantIsGivenBackOnceItsAnswerIsWrittenOrItEnds(t *testing.T) {
	r := newRelayRig(t)
	r.send(call{op: "renew"})
	r.until("the answer", answerTo(0))

	r = newRelayRig(t)
	released := make(chan struct{})
	r.host.Answer("renew", runtimetest.Hold(released, runtimetest.Ok(map[string]any{})))
	r.send(call{op: "renew"})
	waitFor(t, func() bool { return len(r.host.Requests("renew")) == 1 })
	r.end.mu.Lock()
	r.end.closed = true // the answer's write will fail
	r.end.mu.Unlock()
	close(released)
	<-r.relay.done
	if r.relay.cause == nil {
		t.Fatal("a relay whose write failed ended as its ordinary end")
	}
}

// A call whose answer does not come is answered with no status: the runner
// hears a lost answer, as it does for one whose answer does not read.
func TestACallWhoseAnswerIsLostIsAnsweredWithNoStatus(t *testing.T) {
	r := newRelayRig(t)
	r.host.Answer("renew", runtimetest.Status(503, nil))
	r.send(call{op: "renew"})
	if f := r.until("the answer", answerTo(0)); f.Status != 503 {
		t.Fatalf("a refusal was answered %d", f.Status)
	}
	openingOf(t, r.host).close()
	r.send(call{op: "renew"})
	if f := r.until("the answer", answerTo(1)); f.Status != 0 || len(f.Body) != 0 {
		t.Fatalf("a call that reached no CYFR was answered %d with %d bytes", f.Status, len(f.Body))
	}
}

// A runner's call goes to the opening that started its attempt and to no
// other home, and no attempt is bound to an opening it is not of: another
// home's, a later one of its own home, or one whose ids name another home.
func TestARunnersCallGoesToTheOpeningThatStartedItAlone(t *testing.T) {
	issuer, other := runtimetest.Start(t), runtimetest.Start(t)
	openingOf(t, other)
	r := relayOn(t, issuer)
	r.send(call{op: "renew"})
	if f := r.until("the answer", answerTo(0)); f.Status != 200 {
		t.Fatalf("the call was answered %d", f.Status)
	}
	if got := issuer.Requests("renew"); len(got) != 1 || got[0].Refused != "" || got[0].Fields["member"] != issuer.Member {
		t.Fatalf("the issuer saw %v", got)
	}
	if got := other.Requests(""); len(got) != 0 {
		t.Fatalf("another home saw %v", got)
	}
	a := issuer.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: []byte("reagent")})
	for why, o := range map[string]*Opening{
		"another home": openingOf(t, other), "a later opening": openingOf(t, issuer.Again()),
	} {
		if _, ok := boundOf(a.Assignment, a.Keys, o); ok {
			t.Errorf("an attempt is bound to %s", why)
		}
	}
	for why, bend := range map[string]func(*assignment.Assignment){
		"its athanor":   func(a *assignment.Assignment) { a.AthanorID = other.ID("ath_test") },
		"its execution": func(a *assignment.Assignment) { a.ExecutionID = other.ID("exec_1") },
		"its attempt":   func(a *assignment.Assignment) { a.Attempt = other.ID("att_1") },
		"its root":      func(a *assignment.Assignment) { a.RootExecutionID = other.ID("exec_1") },
		"its parent":    func(a *assignment.Assignment) { a.ParentExecutionID = other.ID("exec_1") },
	} {
		bent, keys := a.Assignment, a.Keys
		bend(&bent)
		keys.Attempt = macenvelope.Message{"athanor_id": bent.AthanorID, "execution_id": bent.ExecutionID, "attempt": bent.Attempt,
			"fence": bent.Fence, "generation": bent.Generation, "service": bent.Service}
		if _, ok := boundOf(bent, keys, openingOf(t, issuer)); ok {
			t.Errorf("an attempt is bound whose assignment names another home by %s", why)
		}
	}
	if _, ok := boundOf(a.Assignment, a.Keys, openingOf(t, issuer)); !ok {
		t.Error("an attempt is not bound to its own opening")
	}
}

// A child that is not of its parent's opening is not carried, whatever home
// answers for it.
func TestAChildOfAnotherOpeningIsNotCarried(t *testing.T) {
	r := newRelayRig(t)
	stranger := runtimetest.Start(t)
	parent := stranger.Attempt(runtimetest.AttemptOptions{Service: testService, Boot: testBoot, Reagent: []byte("reagent")})
	child := stranger.Attempt(runtimetest.AttemptOptions{Parent: &parent, Reagent: []byte("child")})
	r.host.Answer("admit_child", runtimetest.Admitted(t, r.attempt, child))
	r.send(call{op: "admit_child", args: map[string]any{"args": map[string]any{}, "child_key": "ck_1", "function": "compute",
		"need": nil, "reference": "r:local.child:0.1.0"}})
	if got := r.answered(0); got.status != 200 {
		t.Fatalf("the admission was answered %+v", got)
	}
	childEnd := *r
	childEnd.attempt = child
	if err := r.end.channel.Admit(child.Assignment.Attempt); err != nil {
		t.Fatal(err)
	}
	childEnd.send(call{op: "renew"})
	r.until("the channel's close", isClose)
	if got := stranger.Requests(""); len(got) != 0 {
		t.Fatalf("the stranger saw %v", got)
	}
}

// The relay's ordinary end, the runner's end of the stream ending, is
// quiet; a frame the codec refuses is its abnormal end, and the runner
// hears why.
func TestTheRelaysOrdinaryEndIsQuietAndARefusedFrameIsNot(t *testing.T) {
	r := newRelayRig(t)
	r.relay.ended()
	<-r.relay.done
	if r.relay.cause != nil {
		t.Fatalf("the ordinary end ended for %v", r.relay.cause)
	}
	r = newRelayRig(t)
	r.relay.deliver([]byte{0, 0, 0, 2, '{', '}'})
	if f := r.until("the channel's close", isClose); f.Reason != "bad_version" {
		t.Fatalf("closed for %q", f.Reason)
	}
	<-r.relay.done
	if r.relay.cause == nil || !errors.Is(r.relay.bind(&binding{}, keeperclient.WriteBound), errRelayClosed) {
		t.Fatal("a refused frame was the relay's ordinary end")
	}
}

// A child CYFR admits is carried: its calls verify under its own keys once
// its parent's admit_child was answered, and not before.
func TestAChildCYFRAdmitsIsCarried(t *testing.T) {
	r := newRelayRig(t)
	child := r.host.Attempt(runtimetest.AttemptOptions{Parent: &r.attempt, Reagent: []byte("child")})
	r.host.Answer("admit_child", runtimetest.Admitted(t, r.attempt, child))
	r.send(call{op: "admit_child", args: map[string]any{"args": map[string]any{}, "child_key": "ck_1", "function": "compute",
		"need": nil, "reference": "r:local.child:0.1.0"}})
	if got := r.answered(0); got.status != 200 {
		t.Fatalf("the admission was answered %+v", got)
	}
	childEnd := *r
	childEnd.attempt = child
	if err := r.end.channel.Admit(child.Assignment.Attempt); err != nil {
		t.Fatal(err)
	}
	childEnd.send(call{op: "renew"})
	if f := r.until("the child's answer", answerTo(1)); f.Status != 200 {
		t.Fatalf("the child's call was answered %d", f.Status)
	}
	if got := r.host.Requests("renew"); len(got) != 1 || got[0].Fields["attempt"] != child.Assignment.Attempt {
		t.Fatalf("CYFR saw %v", got)
	}
}

// nestedArray is an array levels deep.
func nestedArray(levels int) string {
	return strings.Repeat("[", levels) + strings.Repeat("]", levels)
}

// A body as deep as CYFR reads one is posted, a guest's output three levels
// into complete's and a tool's args two levels into tool_call's; one level
// past that closes the channel, nothing of it posted.
func TestABodyAsDeepAsARunnerSendsIsPostedAndOneDeeperClosesTheChannel(t *testing.T) {
	output := wirejson.MaxDepth - 3
	for _, c := range []struct{ op, body string }{
		{"complete", `{"v":5,"op":"complete","args":{"outcome":{"output":` + nestedArray(output) + `,"status":"completed"}}}`},
		{"tool_call", `{"v":5,"op":"tool_call","args":{"action":"read","args":{"items":` + nestedArray(wirejson.MaxDepth-3) + `},"name":"t"}}`},
	} {
		depth, _ := wirejson.Measure([]byte(c.body))
		if depth != wirejson.MaxDepth {
			t.Fatalf("%s's body nests %d", c.op, depth)
		}
		r := newRelayRig(t)
		r.send(call{op: c.op, plaintext: []byte(c.body)})
		if f := r.until("the answer or the close", func(f runnerwire.Frame) bool { return isClose(f) || answerTo(0)(f) }); f.Kind != runnerwire.KindHostAnswer || f.Status == 0 {
			t.Fatalf("a %s %d deep was answered %s %q, status %d", c.op, depth, f.Kind, f.Reason, f.Status)
		}
		if n := len(r.host.Requests(c.op)); n != 1 {
			t.Fatalf("CYFR saw %d %s calls", n, c.op)
		}
	}
	r := newRelayRig(t)
	past := `{"v":5,"op":"complete","args":{"outcome":{"output":` + nestedArray(output+1) + `,"status":"completed"}}}`
	r.send(call{op: "complete", plaintext: []byte(past)})
	if f := r.until("the channel's close", isClose); f.Reason != "malformed_call" {
		t.Fatalf("a body past the bound closed the channel for %q", f.Reason)
	}
	if n := len(r.host.Requests("")); n != 0 {
		t.Fatalf("CYFR saw %d calls of a body past the bound", n)
	}
}

// A body of as many values as CYFR reads is posted, however few bytes they
// are, and one of one more closes the channel with nothing of it built or
// posted.
func TestABodyOfMoreValuesThanCYFRReadsClosesTheChannel(t *testing.T) {
	// The body, its three members, and the args' three beside the list's own.
	body := func(values int) []byte {
		items := strings.TrimSuffix(strings.Repeat("0,", values-8), ",")
		return []byte(`{"v":5,"op":"tool_call","args":{"action":"read","args":{"items":[` + items + `]},"name":"t"}}`)
	}
	r := newRelayRig(t)
	r.send(call{op: "tool_call", plaintext: body(hostapi.MaxBodyValues)})
	if f := r.until("the answer or the close", func(f runnerwire.Frame) bool { return isClose(f) || answerTo(0)(f) }); f.Kind != runnerwire.KindHostAnswer || f.Status == 0 {
		t.Fatalf("a body at the bound was answered %s %q, status %d", f.Kind, f.Reason, f.Status)
	}
	r = newRelayRig(t)
	r.send(call{op: "tool_call", plaintext: body(hostapi.MaxBodyValues + 1)})
	if f := r.until("the channel's close", isClose); f.Reason != "malformed_call" {
		t.Fatalf("a body past the bound closed the channel for %q", f.Reason)
	}
	if n := len(r.host.Requests("")); n != 0 {
		t.Fatalf("CYFR saw %d calls of a body past the bound", n)
	}
}

// A call whose body is past the host API's bound, which CYFR refuses and
// the runner never sends, closes the channel before it is opened, nothing of
// it posted; one at the bound is posted. A sealed body is unpadded
// base64url, whose length is never one more than a multiple of four, so the
// bound's 1,048,576 is reached exactly and the smallest body past it is two
// bytes past.
func TestABodyPastTheHostAPIsBoundClosesTheChannelUnopened(t *testing.T) {
	r := newRelayRig(t)
	fields := r.fieldsOf(0, nil)
	body := func(pad int) []byte {
		return []byte(`{"v":5,"op":"renew","args":{"attempts":[],"pad":"` + strings.Repeat("a", pad) + `"}}`)
	}
	sealedLen := func(pad int) int {
		sealed, err := workerauth.SealCall(r.attempt.Keys.Seal, workerauth.Body, fields, body(pad))
		if err != nil {
			t.Fatal(err)
		}
		return len(sealed)
	}
	at := hostapi.MaxBodyBytes*3/4 - len(body(0))
	for sealedLen(at) < hostapi.MaxBodyBytes {
		at++
	}
	for sealedLen(at) > hostapi.MaxBodyBytes {
		at--
	}
	if sealedLen(at) != hostapi.MaxBodyBytes {
		t.Fatalf("no body seals to the bound's %d bytes", hostapi.MaxBodyBytes)
	}
	r.send(call{op: "renew", plaintext: body(at)})
	if f := r.until("the answer at the bound", answerTo(0)); f.Status != 200 {
		t.Fatalf("a body at the bound was answered %d", f.Status)
	}
	past := at + 1
	if n := sealedLen(past); n != hostapi.MaxBodyBytes+2 {
		t.Fatalf("the smallest body past the bound seals to %d bytes", n)
	}
	r.send(call{op: "renew", plaintext: body(past)})
	if f := r.until("the channel's close", isClose); f.Reason != "malformed_call" {
		t.Fatalf("a body past the bound closed the channel for %q", f.Reason)
	}
	if n := len(r.host.Requests("renew")); n != 1 {
		t.Fatalf("CYFR saw %d renews; the body past the bound reached it", n)
	}
}
