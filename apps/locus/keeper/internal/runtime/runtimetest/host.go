// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package runtimetest is the runtime service's test support: CYFR's host
// API as a test scripts it (Host), and attempts minted on it as CYFR mints
// them. No binary imports it.
package runtimetest

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/cyfr/locus/keeper/internal/runnerwire"
	"github.com/cyfr/locus/keeper/internal/wire/assignment"
	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
	"github.com/cyfr/locus/keeper/internal/wire/workerwire"
)

// Host is CYFR's host API as a test scripts it, on a loopback port: every
// route of the host API, each call verified as CYFR verifies a runner's
// (its header under the attempt's call key, its body the one it names,
// opened under the attempt's seal key) and answered sealed back from the
// test's script. A call of an attempt it did not mint, or one that does not
// verify, is refused 401 and recorded refused.
type Host struct {
	// URL is where it listens, with no trailing slash.
	URL string
	// Member is the member it presents as, which its assignments name.
	Member string

	t   testing.TB
	srv *http.Server

	mu         sync.Mutex
	generation uint64
	seq        int
	attempts   map[string]workerauth.AttemptKeys
	pins       map[string]string
	pinTTL     time.Duration
	scripts    map[string]Script
	artifacts  map[string][]byte
	requests   []Request
	service    *ServiceKey
}

// Request is one call the host saw: its operation, its args and header
// fields, or why it refused it.
type Request struct {
	Op      string
	Args    map[string]any
	Fields  macenvelope.Message
	Refused string
	At      time.Time
	// Plain is a call's body as CYFR opened it.
	Plain []byte
	// Header and Body are a report's, as it was posted.
	Header string
	Body   []byte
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
// 200 of the frames content type whose body is each frame behind its 4-byte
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

// Call is a call a script answers: its header's fields.
type Call struct {
	Fields macenvelope.Message
}

// Script answers one operation's calls.
type Script func(args map[string]any, call Call) Answer

// Start serves a host for t, stopped as t ends.
func Start(t testing.TB) *Host {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	h := &Host{
		URL: "http://" + ln.Addr().String(), Member: "cyfr@127.0.0.1#boot_host",
		t: t, generation: 1, attempts: map[string]workerauth.AttemptKeys{},
		scripts: map[string]Script{}, artifacts: map[string][]byte{},
	}
	h.srv = &http.Server{Handler: http.HandlerFunc(h.serve), ReadHeaderTimeout: 10 * time.Second}
	go func() { _ = h.srv.Serve(ln) }()
	t.Cleanup(func() { _ = h.srv.Close() })
	return h
}

// Close stops the host: a call made after reaches no CYFR.
func (h *Host) Close() { _ = h.srv.Close() }

// Pins answers egress_pin from addresses, each host's IP, as CYFR pins a
// guest's URL to the address it resolves to, for ttl; a host it does not
// hold is refused resolution.
func (h *Host) Pins(addresses map[string]string, ttl time.Duration) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.pins = addresses
	h.pinTTL = ttl
}

// pin is the pin of an egress_pin's URL.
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
		"host": *u.Host, "expires_at": uint64(time.Now().Add(ttl).UnixMilli())})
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

// Artifact registers a component's bytes, which fetch_artifact answers by
// their digest, and answers the digest.
func (h *Host) Artifact(component []byte) string {
	sum := sha256.Sum256(component)
	digest := "sha256:" + hex.EncodeToString(sum[:])
	h.mu.Lock()
	defer h.mu.Unlock()
	h.artifacts[digest] = component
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

func (h *Host) record(r Request) {
	r.At = time.Now()
	h.mu.Lock()
	h.requests = append(h.requests, r)
	h.mu.Unlock()
}

// serve answers one call.
func (h *Host) serve(w http.ResponseWriter, req *http.Request) {
	op, ok := strings.CutPrefix(req.URL.Path, "/host/v1/")
	if _, known := hostapi.Route(op); !ok || !known || req.Method != http.MethodPost {
		http.NotFound(w, req)
		return
	}
	body, err := io.ReadAll(io.LimitReader(req.Body, hostapi.MaxBodyBytes+1))
	if err != nil || len(body) > hostapi.MaxBodyBytes {
		h.refuse(w, op, "too_large", http.StatusRequestEntityTooLarge)
		return
	}
	header := req.Header.Get(workerwire.AuthHeader)
	if isReport(op) {
		h.serveReport(w, req, op, header, body)
		return
	}
	parsed, err := workerauth.Call.Parse(header)
	if err != nil {
		h.refuse(w, op, "malformed", http.StatusUnauthorized)
		return
	}
	attempt, _ := parsed.Message["attempt"].(string)
	h.mu.Lock()
	keys, known := h.attempts[attempt]
	h.mu.Unlock()
	if !known {
		h.refuse(w, op, "unknown_attempt", http.StatusUnauthorized)
		return
	}
	v, err := workerauth.VerifyHostCallHeaderUnder(keys.Call, header, time.Now().UnixMilli())
	if err == nil {
		err = workerauth.VerifyBody(v.BodyHash, body)
	}
	if err != nil {
		h.refuse(w, op, err.Error(), http.StatusUnauthorized)
		return
	}
	plain, err := workerauth.OpenCall(keys.Seal, workerauth.Body, v.Fields, string(body))
	if err != nil {
		h.refuse(w, op, "unsealable", http.StatusBadRequest)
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
		h.refuse(w, op, "malformed", http.StatusBadRequest)
		return
	}
	h.record(Request{Op: op, Args: args, Fields: v.Fields, Plain: plain})
	h.mu.Lock()
	script := h.scripts[op]
	h.mu.Unlock()
	var a Answer
	if script != nil {
		a = script(args, Call{Fields: v.Fields})
	} else {
		a = h.byDefault(op, args)
	}
	h.write(w, req, keys, v.Fields, a)
}

func (h *Host) refuse(w http.ResponseWriter, op, why string, status int) {
	h.record(Request{Op: op, Refused: why})
	w.WriteHeader(status)
	_, _ = w.Write([]byte(`{"v":3,"error":"` + why + `"}`))
}

// write writes a's answer, sealed to the call's fields.
func (h *Host) write(w http.ResponseWriter, req *http.Request, keys workerauth.AttemptKeys, fields macenvelope.Message, a Answer) {
	if a.after > 0 {
		select {
		case <-time.After(a.after):
		case <-req.Context().Done():
			return
		}
	}
	var plain []byte
	switch a.kind {
	case answerHold:
		select {
		case <-a.hold:
		case <-req.Context().Done():
			return
		}
		h.write(w, req, keys, fields, *a.then)
		return
	case answerStatus:
		w.WriteHeader(a.status)
		_, _ = w.Write(a.raw)
		return
	case answerFrames:
		w.Header().Set("content-type", hostapi.FramesContentType)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(a.raw)
		return
	case answerDrop:
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("not an answer"))
		return
	case answerSealed:
		plain = a.raw
	case answerRefused:
		plain, _ = wirejson.Write(workerwire.Error(a.name, a.fields))
	default:
		plain, _ = wirejson.Write(workerwire.Ok(a.value))
	}
	sealed, err := workerauth.SealCall(keys.Seal, workerauth.Answer, fields, plain)
	if err != nil {
		w.WriteHeader(http.StatusInternalServerError)
		return
	}
	w.Header().Set("content-length", strconv.Itoa(len(sealed)))
	w.WriteHeader(http.StatusOK)
	if a.midway != nil {
		half := len(sealed) / 2
		_, _ = w.Write([]byte(sealed[:half]))
		w.(http.Flusher).Flush()
		select {
		case <-a.midway:
		case <-req.Context().Done():
			return
		}
		sealed = sealed[half:]
	}
	_, _ = w.Write([]byte(sealed))
}

// byDefault is what an operation with no script answers: enough for a
// runner to attach, fetch its component, renew, emit and close.
func (h *Host) byDefault(op string, args map[string]any) Answer {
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
		component, ok := h.artifacts[digest]
		h.mu.Unlock()
		if !ok {
			return Refuse("not_found", nil)
		}
		return Ok(base64.StdEncoding.EncodeToString(component))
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
	AthanorID     string
	Component     []byte // its bytes, registered as an artifact
	Type          string // the component's type; reagent when empty
	Input         []byte // its input JSON; {"fixture":true} when nil
	Timeout       time.Duration
	// MaxRequestSize, when not zero, binds the authority to a node whose
	// limits are the zero limits but for it, and for Limits.
	MaxRequestSize uint64
	// Limits, when given, binds the authority to a node whose limits are
	// the zero limits but for these members.
	Limits map[string]any
	// Egress, when given, is the bound node's resources' egress: its
	// domains, methods, schemes and private addresses.
	Egress map[string]any
	// NoHostURL leaves the assignment naming no address.
	NoHostURL bool
	// Parent, when given, makes the attempt that parent's child, of its
	// athanor and root.
	Parent *Attempt
	// Intercepted are the actions the assignment names as intercepted:
	// a formula's children the runner runs itself (execution.run).
	Intercepted []string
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
	if o.Type == "" {
		o.Type = "reagent"
	}
	if o.Input == nil {
		o.Input = []byte(`{"fixture":true}`)
	}
	if o.Timeout == 0 {
		o.Timeout = time.Minute
	}
	if o.AthanorID == "" {
		o.AthanorID = "ath_test"
	}
	if o.Parent != nil {
		o.AthanorID = o.Parent.Assignment.AthanorID
		o.Service = o.Parent.Assignment.Service
		o.Boot = o.Parent.Assignment.Boot
	}
	digest := h.Artifact(o.Component)
	h.mu.Lock()
	h.seq++
	seq := h.seq
	generation := h.generation
	h.mu.Unlock()
	now := uint64(time.Now().UnixMilli())
	execution := "exec_" + id()
	attempt := "att_" + id()
	root := execution
	inputSum := sha256.Sum256(o.Input)
	intercepted := []any{}
	for _, action := range o.Intercepted {
		intercepted = append(intercepted, action)
	}
	payload := map[string]any{
		"v": 1, "generation": generation, "service": o.Service, "boot": o.Boot, "member": h.Member,
		"issued_at": now, "claim_by": now + 30_000, "execution_id": execution, "attempt": attempt, "fence": 1,
		"root_execution_id": root, "athanor_id": o.AthanorID,
		"actor":        map[string]any{"authenticated": true, "user_id": "usr_01a09fee-0000-7000-8000-000000000003"},
		"authority":    authorityOf(o),
		"component":    map[string]any{"ref": o.Type + ":local.fixture-" + strconv.Itoa(seq) + ":0.1.0", "type": o.Type, "digest": digest, "declared_needs": []any{}},
		"input_digest": "sha256:" + hex.EncodeToString(inputSum[:]),
		"timeout_ms":   uint64(o.Timeout.Milliseconds()), "deadline": now + uint64(o.Timeout.Milliseconds()),
		"lease_until": now + 60_000, "intercepted": intercepted,
	}
	if !o.NoHostURL {
		payload["host_url"] = h.URL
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
		"chain": []any{}, "cursor": "unbound", "depth": 0, "invoke_mode": "open_inert"}
	if o.MaxRequestSize == 0 && o.Limits == nil && o.Egress == nil {
		return a
	}
	limits := map[string]any{"batch_timeout": "30s", "max_concurrent_tasks": 1, "max_memory_bytes": 67108864,
		"max_request_size": 1048576, "max_response_size": 5242880,
		"rate_limit": map[string]any{"requests": 100, "window": "1m"}, "timeout": "30s"}
	if o.MaxRequestSize != 0 {
		limits["max_request_size"] = o.MaxRequestSize
	}
	for k, v := range o.Limits {
		limits[k] = v
	}
	node := "reagent:local.bound:0.1.0"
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

// Admitted is the answer to the parent's admit_child that admits child: its
// assignment, its keys sealed under its parent's seal key, as CYFR seals
// them, its input and no vault fields.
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
	return Ok(map[string]any{"assignment": child.Assignment.Token, "attempt_keys": sealed,
		"input": string(child.Input), "secrets": map[string]any{}})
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
