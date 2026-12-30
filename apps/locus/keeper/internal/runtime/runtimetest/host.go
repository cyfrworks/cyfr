// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package runtimetest is the runtime service's test support: a home as a
// test scripts it (Host), which answers what Locus asks and asks Locus over
// the stream it makes, and attempts minted on it as CYFR mints them. No
// binary imports it.
package runtimetest

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/stream"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/locusstream"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// Host is a home as a test scripts it: every callback of the host API, each
// call verified as CYFR verifies a runner's (its header under the attempt's
// call key, its body the one it names, opened under the attempt's seal key)
// and answered sealed back from the test's script. A call of an attempt it
// did not mint, or one that does not verify, is refused 401 and recorded
// refused. It answers over whatever stream it has: one it dials (Dial), or
// one a test gives it (Over).
type Host struct {
	// Home is its id, which every id it gives begins with.
	Home string
	// Member is which opening of the home it is, which its assignments name,
	// and Generation which it is in their order.
	Member     string
	Generation uint64
	// Secret is what every key it has with Locus comes of, in hexadecimal.
	Secret string

	t testing.TB

	mu        sync.Mutex
	streams   map[*stream.Stream]bool
	closed    bool
	seq       int
	attempts  map[string]workerauth.AttemptKeys
	pins      map[string]string
	pinTTL    time.Duration
	scripts   map[string]Script
	artifacts map[string][]byte
	requests  []Request
	left      map[string]int
}

// Request is one call the host saw: its operation, its args and header
// fields, or why it refused it.
type Request struct {
	Op      string
	Args    map[string]any
	Fields  macenvelope.Message
	Refused string
	At      time.Time
	// Plain is a call's body as CYFR opened it, and a report's as it came.
	Plain []byte
}

// Answer is what a script answers a call with.
type Answer struct {
	kind   answerKind
	value  any
	name   string
	fields map[string]any
	status int
	raw    []byte
	hold   <-chan struct{}
	then   *Answer
	after  time.Duration
	// midway, when set, holds a sealed answer after half its body.
	midway <-chan struct{}
	// parts, when set, has a sealed answer written in so many, every apart.
	parts int
	every time.Duration
	// admits is what admits a child, sealed apart before the answer beside it.
	admits any
}

type answerKind int

const (
	answerOk answerKind = iota
	answerRefused
	answerStatus
	answerDrop
	answerHold
	answerSealed
	answerFrames
)

// Ok answers value.
func Ok(value any) Answer { return Answer{kind: answerOk, value: value} }

// Refuse answers the refusal name with its fields.
func Refuse(name string, fields map[string]any) Answer {
	return Answer{kind: answerRefused, name: name, fields: fields}
}

// Status answers status with body, plain and unsealed.
func Status(status int, body []byte) Answer {
	return Answer{kind: answerStatus, status: status, raw: body}
}

// Drop answers a 200 that opens as nothing: a lost answer.
func Drop() Answer { return Answer{kind: answerDrop} }

// Sealed answers plaintext, sealed as an answer: bytes that open and read
// as the test wrote them.
func Sealed(plaintext []byte) Answer { return Answer{kind: answerSealed, raw: plaintext} }

// Frames answers an attached_fetch as CYFR answers an admitted request: a
// 200 of no declared length whose body is each frame behind its 4-byte
// length, unsealed here, since the service relays frames unopened.
func Frames(frames ...[]byte) Answer {
	var body []byte
	for _, f := range frames {
		n := len(f)
		body = append(body, byte(n>>24), byte(n>>16), byte(n>>8), byte(n))
		body = append(body, f...)
	}
	return Answer{kind: answerFrames, raw: body}
}

// Hold holds the call until until closes, then answers then.
func Hold(until <-chan struct{}, then Answer) Answer {
	return Answer{kind: answerHold, hold: until, then: &then}
}

// After answers a after d.
func After(d time.Duration, a Answer) Answer { a.after = d; return a }

// Midway answers a, sealed, its length declared, writing half its body and
// the rest once until closes: an answer whose reading has begun.
func Midway(until <-chan struct{}, a Answer) Answer { a.midway = until; return a }

// Paced answers a, sealed, its length declared, in so many parts, every apart: an
// answer that comes steadily.
func Paced(parts int, every time.Duration, a Answer) Answer {
	a.parts, a.every = parts, every
	return a
}

// Call is a call a script answers: its header's fields.
type Call struct {
	Fields macenvelope.Message
}

// Script answers one operation's calls.
type Script func(args map[string]any, call Call) Answer

// Start is a home for t, whose streams are over as t ends.
func Start(t testing.TB) *Host {
	t.Helper()
	h := &Host{
		Home: homeID(), Member: id(), Generation: 1, Secret: hex.EncodeToString(randomBytes()),
		t: t, streams: map[*stream.Stream]bool{}, attempts: map[string]workerauth.AttemptKeys{},
		scripts: map[string]Script{}, artifacts: map[string][]byte{}, left: map[string]int{},
	}
	t.Cleanup(h.Close)
	return h
}

// homeID is a fresh home's id.
func homeID() string {
	return strings.ToLower(base32.StdEncoding.EncodeToString(randomBytes()[:10]))
}

// Again is the same home opened once more, a generation later: what the
// opening before it gave out is none of its.
func (h *Host) Again() *Host {
	next := Start(h.t)
	next.Home, next.Secret, next.Generation = h.Home, h.Secret, h.Generation+1
	return next
}

// ID is the id the home writes local as.
func (h *Host) ID(local string) string { return h.Home + "/" + local }

// Of is the opening it is.
func (h *Host) Of() locusstream.Opening {
	return locusstream.Opening{Generation: h.Generation, Activation: h.Member}
}

// Close ends its streams, and it has none from then on.
func (h *Host) Close() {
	h.mu.Lock()
	h.closed = true
	open := h.streams
	h.streams = map[*stream.Stream]bool{}
	h.mu.Unlock()
	for s := range open {
		s.Close()
	}
}

// Drop ends the streams it has now, as a connection that breaks does.
func (h *Host) Drop() {
	h.Close()
	h.mu.Lock()
	h.closed = false
	h.mu.Unlock()
}

// Over runs the home's end of a stream over conn, whose hello was welcomed,
// until it is over.
func (h *Host) Over(conn net.Conn) *stream.Stream {
	s := stream.New(conn, stream.Options{Own: locusstream.Home, Heard: func() bool { return true }, Serve: h.serve})
	h.mu.Lock()
	closed := h.closed
	h.streams[s] = !closed
	h.mu.Unlock()
	go func() {
		_ = s.Run()
		h.mu.Lock()
		delete(h.streams, s)
		h.mu.Unlock()
	}()
	if closed {
		s.Close()
	}
	return s
}

// Dial makes the home's stream to the service at address, one of loci, and
// answers its welcome; or why it has none, a stream.Refused where Locus said
// so.
func (h *Host) Dial(address string, loci map[string]ed25519.PublicKey, service ServiceKey) (locusstream.Welcome, *stream.Stream, error) {
	conn, err := stream.Connect(context.Background(), address, loci)
	if err != nil {
		return locusstream.Welcome{}, nil, err
	}
	welcome, err := stream.Greet(conn, service.worker, h.Home, h.Of())
	if err != nil {
		return locusstream.Welcome{}, nil, err
	}
	return welcome, h.Over(conn), nil
}

// Pins answers egress_pin from addresses, each host's IP, as CYFR pins a
// guest's URL to the address it resolves to, for ttl; a host it does not
// hold is refused resolution.
func (h *Host) Pins(addresses map[string]string, ttl time.Duration) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.pins = addresses
	h.pinTTL = ttl
}

// pin is the pin of an egress_pin's URL, naming the number it was asked
// under, as CYFR's pin does.
func (h *Host) pin(args map[string]any) Answer {
	url, _ := args["url"].(string)
	u := network.ParseURI(url)
	h.mu.Lock()
	ip, ok := "", false
	if u.Host != nil {
		ip, ok = h.pins[*u.Host]
	}
	ttl := h.pinTTL
	h.seq++
	id := "pin_" + strconv.Itoa(h.seq)
	h.mu.Unlock()
	if !ok || u.Port == nil {
		return Refuse("resolution", nil)
	}
	port, _ := strconv.Atoi(*u.Port)
	family := 4
	if strings.Contains(ip, ":") {
		family = 6
	}
	return Ok(map[string]any{"id": id, "ip": ip, "family": family, "scheme": u.Scheme, "port": port,
		"host": *u.Host, "expires_at": uint64(time.Now().Add(ttl).UnixMilli()), "ask_no": args["ask_no"]})
}

// Script sets what op answers.
func (h *Host) Script(op string, s Script) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.scripts[op] = s
}

// Answer sets one answer for every call of op.
func (h *Host) Answer(op string, a Answer) {
	h.Script(op, func(map[string]any, Call) Answer { return a })
}

// Artifact registers a reagent's bytes, which fetch_artifact answers by
// their digest, and answers the digest.
func (h *Host) Artifact(reagent []byte) string {
	sum := sha256.Sum256(reagent)
	digest := "sha256:" + hex.EncodeToString(sum[:])
	h.mu.Lock()
	defer h.mu.Unlock()
	h.artifacts[digest] = reagent
	return digest
}

// Requests are the calls the host saw of op ("" for every one), oldest
// first.
func (h *Host) Requests(op string) []Request {
	h.mu.Lock()
	defer h.mu.Unlock()
	var out []Request
	for _, r := range h.requests {
		if op == "" || r.Op == op {
			out = append(out, r)
		}
	}
	return out
}

// Left is how many held calls of op whoever asked waited for no more.
func (h *Host) Left(op string) int {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.left[op]
}

func (h *Host) record(r Request) {
	r.At = time.Now()
	h.mu.Lock()
	h.requests = append(h.requests, r)
	h.mu.Unlock()
}

// serve answers one call.
func (h *Host) serve(a *stream.Asked) {
	ctx := context.Background()
	op := a.Op
	if !hostapi.Known(op) {
		h.refuse(a, "not_found", http.StatusNotFound)
		return
	}
	body, fits, err := a.Question(ctx, hostapi.MaxBodyBytes)
	switch {
	case !fits:
		h.refuse(a, "too_large", http.StatusRequestEntityTooLarge)
		return
	case err != nil:
		return
	case isReport(op):
		h.serveReport(a, body)
		return
	}
	parsed, err := workerauth.Call.Parse(a.Header)
	if err != nil {
		h.refuse(a, "malformed", http.StatusUnauthorized)
		return
	}
	attempt, _ := parsed.Message["attempt"].(string)
	h.mu.Lock()
	keys, known := h.attempts[attempt]
	h.mu.Unlock()
	if !known {
		h.refuse(a, "unknown_attempt", http.StatusUnauthorized)
		return
	}
	v, err := workerauth.VerifyHostCallHeaderUnder(keys.Call, a.Header, time.Now().UnixMilli())
	if err == nil {
		err = workerauth.VerifyBody(v.BodyHash, body)
	}
	if err != nil {
		h.refuse(a, err.Error(), http.StatusUnauthorized)
		return
	}
	plain, err := workerauth.OpenCall(keys.Seal, workerauth.Body, v.Fields, string(body))
	if err != nil {
		h.refuse(a, "unsealable", http.StatusBadRequest)
		return
	}
	// CYFR reads a body of any depth; the stand-in reads what a service
	// passes.
	decoded, err := wirejson.ReadTo(plain, runnerwire.MaxCallDepth)
	var args map[string]any
	if err == nil {
		var named string
		named, args, err = workerwire.ReadRequestBody([]string{op}, decoded)
		if err == nil && named != op {
			err = workerwire.ErrMalformed
		}
	}
	if err != nil {
		h.refuse(a, "malformed", http.StatusBadRequest)
		return
	}
	h.record(Request{Op: op, Args: args, Fields: v.Fields, Plain: plain})
	h.mu.Lock()
	script := h.scripts[op]
	h.mu.Unlock()
	var answer Answer
	if script != nil {
		answer = script(args, Call{Fields: v.Fields})
	} else {
		answer = h.Default(op, args)
	}
	h.write(a, func(half workerauth.Direction, plain []byte) ([]byte, error) {
		sealed, err := workerauth.SealCall(keys.Seal, half, v.Fields, plain)
		return []byte(sealed), err
	}, answer)
}

// isReport is whether op is one of a worker service's own reports.
func isReport(op string) bool { return op == "runner_exited" || op == "report_events" }

// serveReport answers a report plain from the test's script, true by
// default. It carries no header: it is the service's, whose stream it is.
func (h *Host) serveReport(a *stream.Asked, body []byte) {
	decoded, err := wirejson.Read(body)
	var args map[string]any
	if err == nil {
		_, args, err = workerwire.ReadRequestBody([]string{a.Op}, decoded)
	}
	if err != nil || a.Header != "" {
		h.refuse(a, "malformed", http.StatusBadRequest)
		return
	}
	h.record(Request{Op: a.Op, Args: args, Plain: body})
	h.mu.Lock()
	script := h.scripts[a.Op]
	h.mu.Unlock()
	answer := Ok(true)
	if script != nil {
		answer = script(args, Call{})
	}
	h.write(a, func(_ workerauth.Direction, plain []byte) ([]byte, error) { return plain, nil }, answer)
}

func (h *Host) refuse(a *stream.Asked, why string, status int) {
	h.record(Request{Op: a.Op, Refused: why})
	_ = a.Answer(context.Background(), status, []byte(`{"v":5,"error":"`+why+`"}`))
}

// sealer seals one half of an answer.
type sealer func(half workerauth.Direction, plain []byte) ([]byte, error)

// write writes answer, sealed by seal.
func (h *Host) write(a *stream.Asked, seal sealer, answer Answer) {
	ctx := context.Background()
	if answer.after > 0 {
		select {
		case <-time.After(answer.after):
		case <-a.Gone():
			return
		}
	}
	var plain []byte
	switch answer.kind {
	case answerHold:
		select {
		case <-answer.hold:
		case <-a.Gone():
			h.mu.Lock()
			h.left[a.Op]++
			h.mu.Unlock()
			return
		}
		h.write(a, seal, *answer.then)
		return
	case answerStatus:
		_ = a.Answer(ctx, answer.status, answer.raw)
		return
	case answerFrames:
		if a.Begin(http.StatusOK, nil) == nil && a.Write(ctx, answer.raw) == nil {
			_ = a.End()
		}
		return
	case answerDrop:
		_ = a.Answer(ctx, http.StatusOK, []byte("not an answer"))
		return
	case answerSealed:
		plain = answer.raw
	case answerRefused:
		plain, _ = wirejson.Write(workerwire.Error(answer.name, answer.fields))
	default:
		plain, _ = wirejson.Write(workerwire.Ok(answer.value))
	}
	sealed, err := seal(workerauth.Answer, plain)
	if err == nil && answer.admits != nil {
		plain, _ = wirejson.Write(workerwire.Ok(answer.admits))
		var admits []byte
		admits, err = seal(workerauth.Admits, plain)
		sealed = slices.Concat(admits, []byte{workerauth.AdmissionDot}, sealed)
	}
	if err != nil {
		h.t.Errorf("an answer to %s does not seal: %v", a.Op, err)
		return
	}
	if answer.parts > 0 {
		if a.Begin(http.StatusOK, locusstream.Counted(len(sealed))) != nil {
			return
		}
		for part := range slices.Chunk(sealed, (len(sealed)+answer.parts-1)/answer.parts) {
			time.Sleep(answer.every) // sleep-ok: the pace the test's answer comes at
			if a.Write(ctx, part) != nil {
				return
			}
		}
		return
	}
	if answer.midway == nil {
		_ = a.Answer(ctx, http.StatusOK, sealed)
		return
	}
	half := len(sealed) / 2
	if a.Begin(http.StatusOK, locusstream.Counted(len(sealed))) != nil || a.Write(ctx, sealed[:half]) != nil {
		return
	}
	select {
	case <-answer.midway:
	case <-a.Gone():
		return
	}
	_ = a.Write(ctx, sealed[half:])
}

// Default is what an operation with no script answers: enough for a
// runner to attach, fetch its reagent, renew, emit and close.
func (h *Host) Default(op string, args map[string]any) Answer {
	switch op {
	case "attach":
		return Ok(map[string]any{})
	case "renew":
		attempts, _ := args["attempts"].([]any)
		until := uint64(time.Now().Add(time.Minute).UnixMilli())
		out := map[string]any{}
		for _, a := range attempts {
			if id, ok := a.(string); ok {
				out[id] = map[string]any{"lease_until": until}
			}
		}
		return Ok(out)
	case "push_deltas":
		deltas, _ := args["deltas"].([]any)
		out := make([]any, len(deltas))
		for i := range deltas {
			out[i] = `{"ok":true}`
		}
		return Ok(out)
	case "complete":
		outcome, _ := args["outcome"].(map[string]any)
		return Ok(outcome["output"])
	case "fail":
		outcome, _ := args["outcome"].(map[string]any)
		return Ok(outcome["error"])
	case "fetch_artifact":
		digest, _ := args["digest"].(string)
		h.mu.Lock()
		reagent, ok := h.artifacts[digest]
		h.mu.Unlock()
		if !ok {
			return Refuse("not_found", nil)
		}
		return Ok(base64.StdEncoding.EncodeToString(reagent))
	case "take_rate", "record_denial", "release_child":
		return Ok(true)
	case "egress_pin":
		return h.pin(args)
	}
	return Refuse("guest_error", map[string]any{"type": "dispatch_error", "message": "The scripted host has no answer for this call."})
}

// AttemptOptions shape an attempt Host mints.
type AttemptOptions struct {
	Service, Boot string
	// AthanorID is its athanor, by the home's own id for it.
	AthanorID string
	Reagent   []byte // its bytes, registered as an artifact
	// Input is its input, the call document (Prima.Call) the runner calls
	// its reagent with; when nil, compute called with the input "fixture",
	// the one function echo, spin and the hostile guests export.
	Input   []byte
	Timeout time.Duration
	// MaxRequestSize, when not zero, binds the authority to a node whose
	// limits are the zero limits but for it, and for Limits.
	MaxRequestSize uint64
	// Limits, when given, binds the authority to a node whose limits are
	// the zero limits but for these members.
	Limits map[string]any
	// Egress, when given, is the bound node's resources' egress: its
	// domains, methods, schemes and private addresses.
	Egress map[string]any
	// Parent, when given, makes the attempt that parent's child, of its
	// athanor and root.
	Parent *Attempt
}

// Attempt is an attempt as CYFR mints one: its assignment, signed (the
// service and the runner read it without the assign key, and this host
// stands in for CYFR's check of the MAC at attach), its opened keys and
// its input.
type Attempt struct {
	Assignment assignment.Assignment
	Keys       workerauth.AttemptKeys
	Input      []byte

	keyBytes [][]byte
}

// Secrets are an attempt's keys as text in every form a key is written
// (hexadecimal, base64 and base64url), which nothing the service says may
// carry.
func Secrets(a Attempt) []string {
	var out []string
	for _, b := range a.keyBytes {
		out = append(out, textsOf(b)...)
	}
	return out
}

// textsOf is a key's bytes as text in every form a key is written.
func textsOf(b []byte) []string {
	return []string{hex.EncodeToString(b), base64.StdEncoding.EncodeToString(b),
		base64.RawURLEncoding.EncodeToString(b), base64.RawStdEncoding.EncodeToString(b)}
}

// Attempt mints an attempt on h.
func (h *Host) Attempt(o AttemptOptions) Attempt {
	h.t.Helper()
	if o.Input == nil {
		o.Input = []byte(`{"function":"compute","args":{"input":"fixture"}}`)
	}
	if o.Timeout == 0 {
		o.Timeout = time.Minute
	}
	if o.AthanorID == "" {
		o.AthanorID = "ath_test"
	}
	o.AthanorID = h.ID(o.AthanorID)
	if o.Parent != nil {
		o.AthanorID = o.Parent.Assignment.AthanorID
		o.Service = o.Parent.Assignment.Service
		o.Boot = o.Parent.Assignment.Boot
	}
	digest := h.Artifact(o.Reagent)
	h.mu.Lock()
	h.seq++
	seq := h.seq
	generation := h.Generation
	h.mu.Unlock()
	now := uint64(time.Now().UnixMilli())
	execution := h.ID("exec_" + id())
	attempt := h.ID("att_" + id())
	root := execution
	inputSum := sha256.Sum256(o.Input)
	payload := map[string]any{
		"v": 1, "generation": generation, "service": o.Service, "boot": o.Boot, "member": h.Member,
		"issued_at": now, "claim_by": now + 30_000, "execution_id": execution, "attempt": attempt, "fence": 1,
		"root_execution_id": root, "athanor_id": o.AthanorID,
		"actor":        map[string]any{"authenticated": true, "user_id": "usr_01a09fee-0000-7000-8000-000000000003"},
		"authority":    authorityOf(o),
		"reagent":      map[string]any{"ref": "r:local.fixture-" + strconv.Itoa(seq) + ":0.1.0", "digest": digest, "declared_needs": []any{}},
		"input_digest": "sha256:" + hex.EncodeToString(inputSum[:]),
		"timeout_ms":   uint64(o.Timeout.Milliseconds()), "deadline": now + uint64(o.Timeout.Milliseconds()),
		"lease_until": now + 60_000,
	}
	if o.Parent != nil {
		payload["parent_execution_id"] = o.Parent.Assignment.ExecutionID
		payload["root_execution_id"] = o.Parent.Assignment.RootExecutionID
	}
	token := Token(h.t, payload)
	read, err := assignment.Read(token)
	if err != nil {
		h.t.Fatalf("the minted assignment does not read: %v", err)
	}
	callBytes, sealBytes := randomBytes(), randomBytes()
	keys := workerauth.AttemptKeys{
		Attempt: macenvelope.Message{"athanor_id": o.AthanorID, "execution_id": execution, "attempt": attempt,
			"fence": uint64(1), "generation": generation, "service": o.Service},
		Call: key(h.t, callBytes), Seal: key(h.t, sealBytes),
	}
	h.mu.Lock()
	h.attempts[attempt] = keys
	h.mu.Unlock()
	return Attempt{Assignment: read, Keys: keys, Input: o.Input, keyBytes: [][]byte{callBytes, sealBytes}}
}

// authorityOf is an unbound authority, or one bound to a node whose limits
// are the zero limits but for maxRequestSize.
func authorityOf(o AttemptOptions) map[string]any {
	a := map[string]any{"activation": map[string]any{}, "budget": map[string]any{"id": "bgt_AAAAAAAAAAHKmY6r"},
		"chain": []any{}, "cursor": "unbound", "depth": 0}
	if o.MaxRequestSize == 0 && o.Limits == nil && o.Egress == nil {
		return a
	}
	limits := map[string]any{"max_concurrent_tasks": 1, "max_memory_bytes": 67108864,
		"max_request_size": 1048576, "max_response_size": 5242880,
		"rate_limit": map[string]any{"requests": 100, "window": "1m"}, "timeout": "30s"}
	if o.MaxRequestSize != 0 {
		limits["max_request_size"] = o.MaxRequestSize
	}
	for k, v := range o.Limits {
		limits[k] = v
	}
	node := "r:local.bound:0.1.0"
	a["cursor"] = map[string]any{"bound": node}
	a["chain"] = []any{node}
	a["policy"] = map[string]any{"canonical": "jcs-1", "nodes": map[string]any{node: map[string]any{
		"edges": map[string]any{"@ingress": map[string]any{}}, "limits": limits}}}
	a["resources"] = map[string]any{}
	if o.Egress != nil {
		a["resources"] = map[string]any{"egress": o.Egress}
	}
	a["source_ref"] = node
	return a
}

// Admitted is the answer to the parent's admit_child that admits child: what admits
// it, its assignment and its keys sealed under its parent's seal key, as CYFR seals
// them, and beside that its attempt and its input.
func Admitted(t testing.TB, parent, child Attempt) Answer {
	t.Helper()
	named, err := wirejson.Write(map[string]any(child.Keys.Attempt))
	if err != nil {
		t.Fatal(err)
	}
	plain := append(append([]byte(nil), child.keyBytes[0]...), child.keyBytes[1]...)
	box, err := macenvelope.Seal(parent.Keys.Seal, "cyfr-locus/v1/runtime/attempt-keys", workerauth.AttemptFields(),
		child.Keys.Attempt, plain)
	if err != nil {
		t.Fatal(err)
	}
	sealed := macenvelope.EncodeURL(named) + "." + box
	if keys, err := workerauth.OpenAttemptKeys(parent.Keys.Seal, sealed); err != nil || !keys.Call.Equal(child.Keys.Call) {
		t.Fatalf("the child's keys do not open under its parent's: %v", err)
	}
	a := Ok(map[string]any{"attempt": child.Assignment.Attempt, "input": string(child.Input)})
	a.admits = map[string]any{"assignment": child.Assignment.Token, "attempt_keys": sealed}
	return a
}

// Admission is an Admitted answer's two parts: what admits the child, and what is
// beside that.
func (a Answer) Admission() (admits, answer map[string]any) {
	return a.admits.(map[string]any), a.value.(map[string]any)
}

// Token is payload's assignment token: its JSON and a MAC of 32 bytes,
// each base64url without padding.
func Token(t testing.TB, payload map[string]any) string {
	t.Helper()
	data, err := wirejson.Write(payload)
	if err != nil {
		t.Fatal(err)
	}
	mac := make([]byte, 32)
	_, _ = rand.Read(mac)
	return macenvelope.EncodeURL(data) + "." + macenvelope.EncodeURL(mac)
}

func randomBytes() []byte {
	b := make([]byte, 32)
	_, _ = rand.Read(b)
	return b
}

func key(t testing.TB, b []byte) macenvelope.Key {
	k, ok := macenvelope.KeyFromBytes(b)
	if !ok {
		t.Fatal("no key")
	}
	return k
}

// id is a fresh identifier's tail, in the form CYFR's ids take.
func id() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	h := hex.EncodeToString(b)
	return h[0:8] + "-" + h[8:12] + "-7" + h[13:16] + "-8" + h[17:20] + "-" + h[20:32]
}
