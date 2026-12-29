// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runnerwire

import (
	"bytes"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wiretest"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

func load(t *testing.T, file string, v any) {
	t.Helper()
	wiretest.Load(t, file, v)
}

// controlVectors is contracts/vectors/runner_control.json, the vectors of
// Prima.RunnerControl, but its environment, which another package reads.
type controlVectors struct {
	Version       int             `json:"version"`
	MaxLineBytes  int             `json:"max_line_bytes"`
	MaxInputBytes int             `json:"max_input_bytes"`
	MaxInputDepth int             `json:"max_input_depth"`
	MaxOpen       int             `json:"max_open"`
	Valid         json.RawMessage `json:"valid"`
	Invalid       json.RawMessage `json:"invalid"`
	DecodeOnly    json.RawMessage `json:"decode_only"`
	Events        struct {
		MaxLineBytes   int `json:"max_line_bytes"`
		MaxStringBytes int `json:"max_string_bytes"`
		Budget         struct {
			Burst     int `json:"burst"`
			PerSecond int `json:"per_second"`
		} `json:"budget"`
		Roster    json.RawMessage `json:"roster"`
		Valid     json.RawMessage `json:"valid"`
		Invalid   json.RawMessage `json:"invalid"`
		Cut       json.RawMessage `json:"cut"`
		Unwritten json.RawMessage `json:"unwritten"`
	} `json:"events"`
}

func loadControl(t *testing.T) controlVectors {
	t.Helper()
	var v controlVectors
	load(t, "runner_control.json", &v)
	return v
}

// repeated is a vector's line or frame too long to spell: prefix, then
// repeat written times times, then suffix.
type repeated struct {
	Prefix string `json:"prefix"`
	Repeat string `json:"repeat"`
	Times  int    `json:"times"`
	Suffix string `json:"suffix"`
}

func (r repeated) bytes() []byte {
	return []byte(r.Prefix + strings.Repeat(r.Repeat, r.Times) + r.Suffix)
}

type validCase struct {
	Why     string          `json:"why"`
	Sender  string          `json:"sender"`
	Line    string          `json:"line"`
	Message json.RawMessage `json:"message"`
}

func validCases(t *testing.T, raw json.RawMessage, least int) []validCase {
	t.Helper()
	var cases []validCase
	for _, c := range wiretest.Cases(t, raw, least) {
		var v validCase
		wiretest.Decode(t, c, &v, []string{"why", "sender", "line", "message"})
		cases = append(cases, v)
	}
	return cases
}

// eventCase is an event of the vectors and its line.
type eventCase struct {
	Why     string          `json:"why"`
	Message json.RawMessage `json:"message"`
	Line    string          `json:"line"`
}

func eventCases(t *testing.T, raw json.RawMessage, least int) []eventCase {
	t.Helper()
	var cases []eventCase
	for _, c := range wiretest.Cases(t, raw, least) {
		var v eventCase
		wiretest.Decode(t, c, &v, []string{"why", "message", "line"})
		cases = append(cases, v)
	}
	return cases
}

func withNewline(line []byte) []byte { return append(slices.Clip(line), '\n') }

// refusal is err's refusal, the zero Refusal for another error.
func refusal(err error) Refusal {
	var r *Refusal
	if errors.As(err, &r) {
		return *r
	}
	return Refusal{}
}

func hexKey(t *testing.T, s string) macenvelope.Key {
	t.Helper()
	b, err := hex.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	k, ok := macenvelope.KeyFromBytes(b)
	if !ok {
		t.Fatalf("a key of %d bytes", len(b))
	}
	return k
}

// controlMessage is the message a vector's message spells: its input the
// input's bytes as text, its keys' call and seal in hex.
func controlMessage(t *testing.T, raw json.RawMessage) Message {
	t.Helper()
	var peek struct {
		Type string `json:"type"`
	}
	if err := json.Unmarshal(raw, &peek); err != nil {
		t.Fatal(err)
	}
	if Type(peek.Type) == TypeEvent {
		return eventMessage(t, raw)
	}
	var m struct {
		Type       string  `json:"type"`
		Assignment *string `json:"assignment"`
		Input      *string `json:"input"`
		Keys       *struct {
			Attempt struct {
				AthanorID   string `json:"athanor_id"`
				ExecutionID string `json:"execution_id"`
				Attempt     string `json:"attempt"`
				Fence       uint64 `json:"fence"`
				Generation  uint64 `json:"generation"`
				Service     string `json:"service"`
			} `json:"attempt"`
			Call string `json:"call"`
			Seal string `json:"seal"`
		} `json:"keys"`
		ExecutionID *string   `json:"execution_id"`
		Attempt     *string   `json:"attempt"`
		PublicKey   *string   `json:"public_key"`
		Signature   *string   `json:"signature"`
		Clean       *bool     `json:"clean"`
		Runner      *string   `json:"runner"`
		Open        *[]string `json:"open"`
	}
	wiretest.Decode(t, raw, &m, []string{"type"})
	switch Type(m.Type) {
	case TypeAssign:
		if m.Assignment == nil || m.Input == nil || m.Keys == nil {
			t.Fatalf("an assign without its members: %s", raw)
		}
		a := m.Keys.Attempt
		return Assign{Assignment: *m.Assignment, Input: []byte(*m.Input), Keys: workerauth.AttemptKeys{
			Attempt: macenvelope.Message{"athanor_id": a.AthanorID, "execution_id": a.ExecutionID, "attempt": a.Attempt,
				"fence": a.Fence, "generation": a.Generation, "service": a.Service},
			Call: hexKey(t, m.Keys.Call), Seal: hexKey(t, m.Keys.Seal)}}
	case TypeCancelChild:
		return CancelChild{ExecutionID: *m.ExecutionID}
	case TypeVouched:
		return Vouched{ExecutionID: *m.ExecutionID, Attempt: *m.Attempt, Signature: *m.Signature}
	case TypeChild:
		return Child{ExecutionID: *m.ExecutionID, Attempt: *m.Attempt}
	case TypeRecipient:
		return Recipient{ExecutionID: *m.ExecutionID, Attempt: *m.Attempt, PublicKey: *m.PublicKey}
	case TypeComplete:
		return Complete{ExecutionID: *m.ExecutionID, Clean: *m.Clean}
	case TypeExit:
		return Exit{Runner: *m.Runner, Open: *m.Open}
	}
	t.Fatalf("a message of type %q", m.Type)
	return nil
}

// eventMessage is the event a vector's message spells, its metadata's
// integers as uint64.
func eventMessage(t *testing.T, raw json.RawMessage) Event {
	t.Helper()
	var e struct {
		Type         string            `json:"type"`
		Name         string            `json:"name"`
		Measurements map[string]uint64 `json:"measurements"`
		Metadata     json.RawMessage   `json:"metadata"`
	}
	wiretest.Decode(t, raw, &e, []string{"type", "name", "measurements", "metadata"})
	decoder := json.NewDecoder(bytes.NewReader(e.Metadata))
	decoder.UseNumber()
	var metadata map[string]any
	if err := decoder.Decode(&metadata); err != nil || metadata == nil {
		t.Fatalf("metadata %s: %v", e.Metadata, err)
	}
	for name, v := range metadata {
		if n, ok := v.(json.Number); ok {
			u, err := strconv.ParseUint(string(n), 10, 64)
			if err != nil {
				t.Fatalf("metadata %s: %v", name, err)
			}
			metadata[name] = u
		}
	}
	return Event{Name: e.Name, Measurements: e.Measurements, Metadata: metadata}
}

func sameMessage(a, b Message) bool {
	switch a := a.(type) {
	case Assign:
		b, ok := b.(Assign)
		return ok && a.Assignment == b.Assignment && bytes.Equal(a.Input, b.Input) &&
			reflect.DeepEqual(a.Keys.Attempt, b.Keys.Attempt) && a.Keys.Call.Equal(b.Keys.Call) && a.Keys.Seal.Equal(b.Keys.Seal)
	case Exit:
		b, ok := b.(Exit)
		return ok && a.Runner == b.Runner && slices.Equal(a.Open, b.Open)
	}
	return reflect.DeepEqual(a, b)
}

// decodesTo checks that line decodes to want, with its newline and
// without.
func decodesTo(t *testing.T, why string, line []byte, want Message) {
	t.Helper()
	bare := bytes.TrimSuffix(line, []byte("\n"))
	for _, l := range [][]byte{bare, withNewline(bare)} {
		got, err := Decode(l)
		if err != nil || !sameMessage(got, want) {
			t.Errorf("%s: decodes to %v, %v", why, got, err)
		}
	}
}

// refusedAs checks that line, with its newline and without, is refused
// for reason, naming field.
func refusedAs(t *testing.T, why string, line []byte, reason Reason, field string) {
	t.Helper()
	for _, l := range [][]byte{line, withNewline(line)} {
		got, err := Decode(l)
		if r := refusal(err); got != nil || r != (Refusal{reason, field}) {
			t.Errorf("%s: %v, %v where %s %q is due", why, got, err, reason, field)
		}
	}
}

func TestTheControlFiguresAreTheVectors(t *testing.T) {
	v := loadControl(t)
	got := []int{ControlVersion, MaxLineBytes, MaxInputBytes, MaxInputDepth, MaxOpen,
		MaxEventLineBytes, MaxEventStringBytes, EventBurst, EventsPerSecond}
	want := []int{v.Version, v.MaxLineBytes, v.MaxInputBytes, v.MaxInputDepth, v.MaxOpen,
		v.Events.MaxLineBytes, v.Events.MaxStringBytes, v.Events.Budget.Burst, v.Events.Budget.PerSecond}
	if !slices.Equal(got, want) {
		t.Fatalf("the figures %v, the vectors' %v", got, want)
	}
	// The line holds the largest input in base64 with room beside it, an
	// exit fits the runner_exited report it becomes, and an event's line
	// is the channel's smaller one.
	if MaxLineBytes < (MaxInputBytes+2)/3*4+1<<20 || MaxOpen*(256+4) >= hostapi.MaxBodyBytes ||
		MaxEventLineBytes >= MaxLineBytes || EventsPerSecond > EventBurst {
		t.Error("the bounds do not hold each other")
	}
}

func TestEveryValidLineDecodesToItsMessageAndItsMessageEncodesToIt(t *testing.T) {
	v := loadControl(t)
	for _, c := range validCases(t, v.Valid, 7) {
		want := controlMessage(t, c.Message)
		if len(c.Line) > MaxLineBytes {
			t.Errorf("%s: a line of %d bytes", c.Why, len(c.Line))
		}
		decodesTo(t, c.Why, []byte(c.Line), want)
		if got, err := Encode(want); err != nil || string(got) != c.Line+"\n" {
			t.Errorf("%s: encodes to %q, %v", c.Why, got, err)
		}
		if want.Type().Sender() != Side(c.Sender) {
			t.Errorf("%s: sent by %s", c.Why, want.Type().Sender())
		}
	}
}

// An assign carries what start was given, its keys opened: the attempt
// keys worker_auth.json seals for the service open to the keys the valid
// assign carries.
func TestAnAssignCarriesTheKeysItsServiceOpened(t *testing.T) {
	v := loadControl(t)
	var auth struct {
		Keys              map[string]string `json:"keys"`
		SealedAttemptKeys struct {
			Sealed string          `json:"sealed"`
			IV     json.RawMessage `json:"iv_hex"`
		} `json:"sealed_attempt_keys"`
	}
	load(t, "worker_auth.json", &auth)
	opened, err := workerauth.OpenAttemptKeys(hexKey(t, auth.Keys["dispatch_seal_hex"]), auth.SealedAttemptKeys.Sealed)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range validCases(t, v.Valid, 7) {
		m, err := Decode([]byte(c.Line))
		a, isAssign := m.(Assign)
		if err != nil || !isAssign {
			continue
		}
		if !reflect.DeepEqual(a.Keys.Attempt, opened.Attempt) || !a.Keys.Call.Equal(opened.Call) || !a.Keys.Seal.Equal(opened.Seal) ||
			!a.Keys.Call.Equal(hexKey(t, auth.Keys["attempt_call_hex"])) || !a.Keys.Seal.Equal(hexKey(t, auth.Keys["attempt_seal_hex"])) {
			t.Errorf("%s: the keys are not the ones the service opens", c.Why)
		}
		if !strings.Contains(c.Line, base64.StdEncoding.EncodeToString(a.Input)) {
			t.Errorf("%s: the input is not on the line in base64", c.Why)
		}
		return
	}
	t.Fatal("no valid assign")
}

func TestEveryDecodeOnlyLineDecodesToItsMessageWhichEncodesOtherwise(t *testing.T) {
	v := loadControl(t)
	for _, raw := range wiretest.Cases(t, v.DecodeOnly, 2) {
		var c struct {
			Why     string          `json:"why"`
			Line    string          `json:"line"`
			Message json.RawMessage `json:"message"`
		}
		wiretest.Decode(t, raw, &c, []string{"why", "line", "message"})
		want := controlMessage(t, c.Message)
		got, err := Decode([]byte(c.Line))
		if err != nil || !sameMessage(got, want) {
			t.Errorf("%s: decodes to %v, %v", c.Why, got, err)
		}
		if line, err := Encode(want); err != nil || string(line) == c.Line+"\n" {
			t.Errorf("%s: encodes to %q, %v", c.Why, line, err)
		}
	}
}

type invalidCase struct {
	Why          string    `json:"why"`
	Reason       string    `json:"reason"`
	Field        *string   `json:"field"`
	Line         *string   `json:"line"`
	RepeatedLine *repeated `json:"repeated_line"`
	LineBytes    *int      `json:"line_bytes"`
}

func invalidCases(t *testing.T, raw json.RawMessage) []invalidCase {
	t.Helper()
	var cases []invalidCase
	for _, c := range wiretest.Cases(t, raw, 66) {
		var v invalidCase
		wiretest.Decode(t, c, &v, []string{"why", "reason"})
		if (v.Line == nil) == (v.RepeatedLine == nil) {
			t.Fatalf("%s: a line or a repeated line, and not both", v.Why)
		}
		cases = append(cases, v)
	}
	return cases
}

func (c invalidCase) line() []byte {
	if c.Line != nil {
		return []byte(*c.Line)
	}
	return c.RepeatedLine.bytes()
}

func (c invalidCase) field() string {
	if c.Field == nil {
		return ""
	}
	return *c.Field
}

func TestEveryInvalidLineIsRefusedWithItsReason(t *testing.T) {
	v := loadControl(t)
	for _, c := range invalidCases(t, v.Invalid) {
		line := c.line()
		if c.LineBytes != nil && len(line) != *c.LineBytes {
			t.Errorf("%s: a line of %d bytes", c.Why, len(line))
		}
		refusedAs(t, c.Why, line, Reason(c.Reason), c.field())
	}
}

func TestEveryTypeHasAValidVectorAndEveryReasonAnInvalidOne(t *testing.T) {
	v := loadControl(t)
	types := map[Type]bool{}
	for _, c := range validCases(t, v.Valid, 7) {
		types[controlMessage(t, c.Message).Type()] = true
	}
	for _, c := range eventCases(t, v.Events.Valid, 11) {
		types[controlMessage(t, c.Message).Type()] = true
	}
	for _, ty := range Types() {
		if !types[ty] {
			t.Errorf("no valid %s", ty)
		}
	}
	if len(types) != len(Types()) {
		t.Errorf("valid messages of %d types", len(types))
	}
	reasons, fields := map[string]bool{}, map[string]bool{}
	for _, c := range invalidCases(t, v.Invalid) {
		reasons[c.Reason] = true
		fields[c.field()] = true
	}
	for _, r := range []Reason{OversizeLine, Malformed, BadVersion, UnknownType, UnknownField, MissingField, WrongType, InvalidField, Oversize} {
		if !reasons[string(r)] {
			t.Errorf("no line refused %s", r)
		}
	}
	if len(reasons) != 9 {
		t.Errorf("lines refused for %d reasons", len(reasons))
	}
	for _, f := range []string{"input", "open", "clean", "keys", "keys.call", "keys.attempt.fence"} {
		if !fields[f] {
			t.Errorf("no line refused for %s", f)
		}
	}
}

func TestTheSendersAreTheServiceForWhatItAsksAndAnswersAndTheRunnerForTheRest(t *testing.T) {
	want := map[Type]Side{TypeAssign: Service, TypeCancelChild: Service, TypeVouched: Service, TypeChild: Runner, TypeRecipient: Runner, TypeComplete: Runner,
		TypeExit: Runner, TypeEvent: Runner, "start": ""}
	for ty, side := range want {
		if ty.Sender() != side {
			t.Errorf("%s is sent by %q", ty, ty.Sender())
		}
	}
}

// memberType is a roster member's type as the vectors spell it.
func memberType(t *testing.T, raw json.RawMessage) MemberType {
	t.Helper()
	var m struct {
		Type  *string   `json:"type"`
		OneOf *[]string `json:"one_of"`
		Or    *string   `json:"or"`
	}
	wiretest.Decode(t, raw, &m, nil)
	switch {
	case m.Type != nil && m.OneOf == nil && m.Or == nil:
		kinds := map[string]MemberKind{"integer": MemberInteger, "string": MemberString}
		if kinds[*m.Type] == 0 {
			t.Fatalf("a member of type %q", *m.Type)
		}
		return MemberType{Kind: kinds[*m.Type]}
	case m.Type == nil && m.OneOf != nil && m.Or == nil:
		return MemberType{Kind: MemberOneOf, Words: *m.OneOf}
	case m.Type == nil && m.OneOf != nil && *m.Or == "http_status":
		return MemberType{Kind: MemberOneOf, Words: *m.OneOf, HTTPStatus: true}
	}
	t.Fatalf("a member type %s", raw)
	return MemberType{}
}

// orderedMembers are an object's members in the vectors' order, the
// wire's.
func orderedMembers(t *testing.T, raw json.RawMessage) []EventMember {
	t.Helper()
	decoder := json.NewDecoder(bytes.NewReader(raw))
	if tok, err := decoder.Token(); err != nil || tok != json.Delim('{') {
		t.Fatalf("no object: %s", raw)
	}
	members := []EventMember{}
	for decoder.More() {
		tok, err := decoder.Token()
		if err != nil {
			t.Fatal(err)
		}
		var typ json.RawMessage
		if err := decoder.Decode(&typ); err != nil {
			t.Fatal(err)
		}
		members = append(members, EventMember{Name: tok.(string), Type: memberType(t, typ)})
	}
	return members
}

func TestTheRosterIsTheVectorsEventByEventAndMemberByMemberInWireOrder(t *testing.T) {
	v := loadControl(t)
	var want []EventEntry
	for _, raw := range wiretest.Cases(t, v.Events.Roster, 5) {
		var e struct {
			Name         string          `json:"name"`
			Measurements json.RawMessage `json:"measurements"`
			Metadata     json.RawMessage `json:"metadata"`
		}
		wiretest.Decode(t, raw, &e, []string{"name", "measurements", "metadata"})
		want = append(want, EventEntry{Name: e.Name, Measurements: orderedMembers(t, e.Measurements), Metadata: orderedMembers(t, e.Metadata)})
	}
	if got := Roster(); !reflect.DeepEqual(got, want) {
		t.Fatalf("the roster %v, the vectors' %v", got, want)
	}
}

func TestEveryValidEventEncodesToItsLineAndDecodesToItsMessage(t *testing.T) {
	v := loadControl(t)
	names := map[string]bool{}
	for _, c := range eventCases(t, v.Events.Valid, 11) {
		want := eventMessage(t, c.Message)
		names[want.Name] = true
		if !strings.HasSuffix(c.Line, "\n") || len(c.Line)-1 > MaxEventLineBytes {
			t.Errorf("%s: a line of %d bytes", c.Why, len(c.Line))
		}
		if got, err := Encode(want); err != nil || string(got) != c.Line {
			t.Errorf("%s: encodes to %q, %v", c.Why, got, err)
		}
		decodesTo(t, c.Why, []byte(c.Line), want)
	}
	for _, e := range Roster() {
		if !names[e.Name] {
			t.Errorf("no valid %s", e.Name)
		}
	}
	if len(names) != len(Roster()) {
		t.Errorf("valid events of %d names", len(names))
	}
}

// A system_time is a current clock's in microseconds: after 2026-01-01
// and within the integer domain, which nanoseconds now pass.
func TestSystemTimeIsMicrosecondsSinceTheEpoch(t *testing.T) {
	v := loadControl(t)
	times := 0
	for _, c := range eventCases(t, v.Events.Valid, 11) {
		if at, ok := eventMessage(t, c.Message).Measurements["system_time"]; ok {
			times++
			if at <= 1_767_225_600_000_000 || at > macenvelope.MaxInteger {
				t.Errorf("%s: a system_time of %d", c.Why, at)
			}
		}
	}
	now := time.Now()
	if times == 0 || now.UnixMicro() > macenvelope.MaxInteger || now.UnixNano() <= macenvelope.MaxInteger {
		t.Errorf("%d system_times, now %d µs", times, now.UnixMicro())
	}
}

func TestEveryInvalidEventLineIsRefusedWithItsRefusal(t *testing.T) {
	v := loadControl(t)
	refusals := map[Refusal]bool{}
	for _, raw := range wiretest.Cases(t, v.Events.Invalid, 35) {
		var c struct {
			Why     string `json:"why"`
			Line    string `json:"line"`
			Refusal struct {
				Reason string  `json:"reason"`
				Field  *string `json:"field"`
			} `json:"refusal"`
		}
		wiretest.Decode(t, raw, &c, []string{"why", "line", "refusal"})
		r := Refusal{Reason: Reason(c.Refusal.Reason)}
		if c.Refusal.Field != nil {
			r.Field = *c.Refusal.Field
		}
		refusals[r] = true
		refusedAs(t, c.Why, []byte(c.Line), r.Reason, r.Field)
		if r.Reason == OversizeLine && len(c.Line) != MaxEventLineBytes+1 {
			t.Errorf("%s: a line of %d bytes", c.Why, len(c.Line))
		}
	}
	for _, r := range []Refusal{{InvalidField, "name"}, {UnknownField, "measurements.bytes"}, {UnknownField, "metadata.authority"},
		{MissingField, "measurements.system_time"}, {MissingField, "metadata.status"}, {WrongType, "measurements.duration_ms"},
		{WrongType, "metadata.entry_ref"}, {InvalidField, "measurements.duration_ms"}, {InvalidField, "measurements.system_time"},
		{InvalidField, "metadata.status"}, {Oversize, "metadata.action"}, {OversizeLine, ""}} {
		if !refusals[r] {
			t.Errorf("no event line refused %v", r)
		}
	}
}

func TestEveryCutEventEncodesWithItsLongStringsCutOnACharacterBoundary(t *testing.T) {
	v := loadControl(t)
	long, inside := false, false
	for _, c := range eventCases(t, v.Events.Cut, 6) {
		want := eventMessage(t, c.Message)
		if got, err := Encode(want); err != nil || string(got) != c.Line {
			t.Errorf("%s: encodes to %q, %v", c.Why, got, err)
		}
		m, err := Decode([]byte(c.Line))
		read, isEvent := m.(Event)
		if err != nil || !isEvent || !reflect.DeepEqual(read.Measurements, want.Measurements) {
			t.Errorf("%s: the line decodes to %v, %v", c.Why, m, err)
			continue
		}
		for name, value := range want.Metadata {
			held := read.Metadata[name]
			s, isString := value.(string)
			if !isString || len(s) <= MaxEventStringBytes {
				if !reflect.DeepEqual(held, value) {
					t.Errorf("%s: %s reads %v", c.Why, name, held)
				}
				continue
			}
			long = long || len(s) == MaxEventStringBytes+1
			inside = inside || !utf8.ValidString(s[:MaxEventStringBytes])
			// The longest prefix within the bound that ends on a boundary.
			h, _ := held.(string)
			if !strings.HasPrefix(s, h) || len(h) > MaxEventStringBytes || len(h) <= MaxEventStringBytes-4 ||
				!utf8.ValidString(h) || !utf8.ValidString(s[len(h):]) {
				t.Errorf("%s: %s is cut to %d bytes", c.Why, name, len(h))
			}
		}
	}
	if !long || !inside {
		t.Errorf("a string of one byte past the bound %v, one whose cut falls inside a character %v", long, inside)
	}
}

func TestEveryUnwrittenEventIsRefusedByTheEncoder(t *testing.T) {
	v := loadControl(t)
	for _, raw := range wiretest.Cases(t, v.Events.Unwritten, 3) {
		var c struct {
			Why     string          `json:"why"`
			Message json.RawMessage `json:"message"`
		}
		wiretest.Decode(t, raw, &c, []string{"why", "message"})
		if line, err := Encode(eventMessage(t, c.Message)); line != nil || refusal(err) == (Refusal{}) {
			t.Errorf("%s: %q, %v", c.Why, line, err)
		}
	}
}

// validAssign is the vectors' valid assign: its line and its message.
func validAssign(t *testing.T) (string, Assign) {
	t.Helper()
	for _, c := range validCases(t, loadControl(t).Valid, 7) {
		if a, ok := controlMessage(t, c.Message).(Assign); ok {
			return c.Line, a
		}
	}
	t.Fatal("no valid assign")
	return "", Assign{}
}

func TestAnAssignsKeysAreCheckedMemberByMemberNamedByPath(t *testing.T) {
	line, assign := validAssign(t)
	at := strings.Index(line, `,"keys":`)
	if at < 0 || !strings.HasSuffix(line, "}") {
		t.Fatal("the assign's keys are not its last member")
	}
	withKeys := func(keys any) []byte {
		b, err := json.Marshal(keys)
		if err != nil {
			t.Fatal(err)
		}
		return []byte(line[:at] + `,"keys":` + string(b) + "}")
	}
	keys := func() map[string]any {
		var k struct {
			Keys map[string]any `json:"keys"`
		}
		decoder := json.NewDecoder(strings.NewReader(line))
		decoder.UseNumber()
		if err := decoder.Decode(&k); err != nil {
			t.Fatal(err)
		}
		return k.Keys
	}
	if m, err := Decode(withKeys(keys())); err != nil || !sameMessage(m, assign) {
		t.Fatalf("the keys rewritten read %v, %v", m, err)
	}
	with := func(change func(map[string]any)) map[string]any {
		k := keys()
		change(k)
		return k
	}
	attempt := func(change func(map[string]any)) map[string]any {
		return with(func(k map[string]any) { change(k["attempt"].(map[string]any)) })
	}
	for _, c := range []struct {
		why  string
		keys any
		want Refusal
	}{
		{"keys as a string", "opened", Refusal{WrongType, "keys"}},
		{"keys as null", nil, Refusal{WrongType, "keys"}},
		{"an extra member", with(func(k map[string]any) { k["boot"] = "boot_1" }), Refusal{UnknownField, "keys.boot"}},
		{"no seal", with(func(k map[string]any) { delete(k, "seal") }), Refusal{MissingField, "keys.seal"}},
		{"a short call key", with(func(k map[string]any) { k["call"] = k["call"].(string)[:63] }), Refusal{InvalidField, "keys.call"}},
		{"an uppercase seal key", with(func(k map[string]any) { k["seal"] = strings.ToUpper(k["seal"].(string)) }), Refusal{InvalidField, "keys.seal"}},
		{"a numeric call key", with(func(k map[string]any) { k["call"] = 1 }), Refusal{WrongType, "keys.call"}},
		{"the attempt as a list", with(func(k map[string]any) { k["attempt"] = []any{} }), Refusal{WrongType, "keys.attempt"}},
		{"an attempt member of another shape", attempt(func(a map[string]any) { a["boot"] = "b" }), Refusal{UnknownField, "keys.attempt.boot"}},
		{"an attempt without its service", attempt(func(a map[string]any) { delete(a, "service") }), Refusal{MissingField, "keys.attempt.service"}},
		{"a fence as text", attempt(func(a map[string]any) { a["fence"] = "2" }), Refusal{WrongType, "keys.attempt.fence"}},
		{"a fence as a fraction", attempt(func(a map[string]any) { a["fence"] = json.Number("2.0") }), Refusal{WrongType, "keys.attempt.fence"}},
		{"a negative generation", attempt(func(a map[string]any) { a["generation"] = -1 }), Refusal{InvalidField, "keys.attempt.generation"}},
		{"a generation past 2^53 - 1", attempt(func(a map[string]any) { a["generation"] = json.Number("9007199254740992") }), Refusal{InvalidField, "keys.attempt.generation"}},
		{"an athanor id with a space", attempt(func(a map[string]any) { a["athanor_id"] = "ath 1" }), Refusal{InvalidField, "keys.attempt.athanor_id"}},
	} {
		if _, err := Decode(withKeys(c.keys)); refusal(err) != c.want {
			t.Errorf("%s: %v", c.why, err)
		}
	}
}

// An input of exactly MaxInputBytes and an exit of exactly MaxOpen
// attempts round-trip; one past either is refused.
func TestAnInputAndAnExitAtTheirBoundRoundTripAndOnePastIsRefused(t *testing.T) {
	_, assign := validAssign(t)
	assign.Input = make([]byte, MaxInputBytes)
	line, err := Encode(assign)
	if err != nil || len(line)-1 > MaxLineBytes {
		t.Fatalf("an input at the bound: %d bytes, %v", len(line), err)
	}
	decodesTo(t, "an input at the bound", line, assign)
	assign.Input = append(assign.Input, 0)
	if _, err := Encode(assign); refusal(err) != (Refusal{InvalidField, "input"}) {
		t.Errorf("an input past the bound: %v", err)
	}

	exit := Exit{Runner: "run_01a09fee-1c2d-7e3f-8a4b-5c6d7e8f9a0b"}
	for i := 1; i <= MaxOpen; i++ {
		exit.Open = append(exit.Open, "att_"+strconv.Itoa(i))
	}
	line, err = Encode(exit)
	if err != nil {
		t.Fatal(err)
	}
	decodesTo(t, "an exit at the bound", line, exit)
	exit.Open = append([]string{"att_0"}, exit.Open...)
	if _, err := Encode(exit); refusal(err) != (Refusal{InvalidField, "open"}) {
		t.Errorf("an exit past the bound: %v", err)
	}
	over, _ := json.Marshal(map[string]any{"v": 1, "type": "exit", "runner": exit.Runner, "open": exit.Open})
	refusedAs(t, "an exit past the bound", over, Oversize, "open")
}

func storageEvent() Event {
	return Event{Name: "storage.call", Measurements: map[string]uint64{"duration_ms": 3},
		Metadata: map[string]any{"entry_ref": "r:local.daily-report", "action": "read", "status": "ok"}}
}

// Encode refuses what Decode would refuse, naming the member as Decode
// would, since the message is its caller's own.
func TestEncodeRefusesWhatDecodeWouldRefuse(t *testing.T) {
	_, assign := validAssign(t)
	withAttempt := func(change func(macenvelope.Message)) Assign {
		a := assign
		a.Keys.Attempt = macenvelope.Message{}
		for k, v := range assign.Keys.Attempt {
			a.Keys.Attempt[k] = v
		}
		change(a.Keys.Attempt)
		return a
	}
	event := func(change func(*Event)) Event {
		e := storageEvent()
		change(&e)
		return e
	}
	metadata := func(name string, v any) Event {
		return event(func(e *Event) { e.Metadata[name] = v })
	}
	http := func(status any) Event {
		return Event{Name: "http.request", Measurements: map[string]uint64{"duration_ms": 1, "system_time": 1},
			Metadata: map[string]any{"entry_ref": "c", "method": "GET", "hostname": "h", "status": status}}
	}
	for _, status := range []any{uint64(100), uint64(599), 200, "timeout"} {
		if _, err := Encode(http(status)); err != nil {
			t.Errorf("an http.request of status %v: %v", status, err)
		}
	}
	for i, c := range []struct {
		m    Message
		want Refusal
	}{
		{nil, Refusal{UnknownType, ""}},
		{&Complete{ExecutionID: "exec_1", Clean: true}, Refusal{UnknownType, ""}},
		{Exit{Runner: "", Open: []string{}}, Refusal{InvalidField, "runner"}},
		{Exit{Runner: strings.Repeat("r", 257)}, Refusal{InvalidField, "runner"}},
		{Exit{Runner: "run_1", Open: []string{"att 1"}}, Refusal{InvalidField, "open"}},
		{Complete{ExecutionID: "exec 1"}, Refusal{InvalidField, "execution_id"}},
		{CancelChild{}, Refusal{InvalidField, "execution_id"}},
		{Child{ExecutionID: "exec_1", Attempt: "att\x7f"}, Refusal{InvalidField, "attempt"}},
		{Assign{Assignment: "", Keys: assign.Keys}, Refusal{InvalidField, "assignment"}},
		{Assign{Assignment: "a b", Keys: assign.Keys}, Refusal{InvalidField, "assignment"}},
		{Assign{Assignment: assign.Assignment, Keys: workerauth.AttemptKeys{Attempt: assign.Keys.Attempt, Seal: assign.Keys.Seal}}, Refusal{InvalidField, "keys.call"}},
		{withAttempt(func(a macenvelope.Message) { delete(a, "service") }), Refusal{MissingField, "keys.attempt.service"}},
		{withAttempt(func(a macenvelope.Message) { a["boot"] = "b" }), Refusal{UnknownField, "keys.attempt.boot"}},
		{withAttempt(func(a macenvelope.Message) { a["fence"] = "2" }), Refusal{InvalidField, "keys.attempt.fence"}},
		{withAttempt(func(a macenvelope.Message) { a["generation"] = -1 }), Refusal{InvalidField, "keys.attempt.generation"}},
		{withAttempt(func(a macenvelope.Message) { a["athanor_id"] = "ath 1" }), Refusal{InvalidField, "keys.attempt.athanor_id"}},
		{event(func(e *Event) { e.Name = "storage.write" }), Refusal{InvalidField, "name"}},
		{event(func(e *Event) { e.Measurements = nil }), Refusal{MissingField, "measurements.duration_ms"}},
		{event(func(e *Event) { e.Measurements["bytes"] = 1 }), Refusal{UnknownField, "measurements.bytes"}},
		{event(func(e *Event) { e.Measurements["duration_ms"] = 1 << 53 }), Refusal{InvalidField, "measurements.duration_ms"}},
		{event(func(e *Event) { delete(e.Metadata, "status") }), Refusal{MissingField, "metadata.status"}},
		{metadata("status", "timeout"), Refusal{InvalidField, "metadata.status"}},
		{metadata("status", uint64(200)), Refusal{InvalidField, "metadata.status"}},
		{metadata("action", nil), Refusal{InvalidField, "metadata.action"}},
		{metadata("action", "\xff"), Refusal{InvalidField, "metadata.action"}},
		{metadata("action", 7), Refusal{InvalidField, "metadata.action"}},
		{metadata("authority", "{}"), Refusal{UnknownField, "metadata.authority"}},
		{http(uint64(99)), Refusal{InvalidField, "metadata.status"}},
		{http(600), Refusal{InvalidField, "metadata.status"}},
		{http("200"), Refusal{InvalidField, "metadata.status"}},
		{http("ok"), Refusal{InvalidField, "metadata.status"}},
		{http(200.0), Refusal{InvalidField, "metadata.status"}},
	} {
		if line, err := Encode(c.m); line != nil || refusal(err) != c.want {
			t.Errorf("%d: %v, %v where %v is due", i, line, err, c.want)
		}
	}
}

// An event's line still past the bound once its strings are cut is no
// frame; the same event with one string short is.
func TestAnEventPastTheLineBoundOnceCutIsRefusedAndOneWithinItIsWritten(t *testing.T) {
	escaped := strings.Repeat("\x01", MaxEventStringBytes)
	e := Event{Name: "http.request", Measurements: map[string]uint64{"duration_ms": 1, "system_time": 1},
		Metadata: map[string]any{"entry_ref": escaped, "method": escaped, "hostname": escaped, "status": uint64(200)}}
	if _, err := Encode(e); refusal(err) != (Refusal{OversizeLine, ""}) {
		t.Errorf("a line past the bound: %v", err)
	}
	e.Metadata["hostname"] = "h"
	line, err := Encode(e)
	if err != nil {
		t.Fatal(err)
	}
	decodesTo(t, "a line within the bound", line, e)
}

func TestAnEventNamesTheExecutionsItsMetadataCarries(t *testing.T) {
	v := loadControl(t)
	named := 0
	for _, c := range eventCases(t, v.Events.Valid, 11) {
		e := eventMessage(t, c.Message)
		var want []string
		for _, name := range []string{"execution_id", "parent_execution_id"} {
			if id, ok := e.Metadata[name].(string); ok {
				want = append(want, id)
			}
		}
		named += len(want)
		if got := e.Executions(); !slices.Equal(got, want) {
			t.Errorf("%s names %v", c.Why, got)
		}
	}
	if named == 0 {
		t.Error("no event names an execution")
	}
}

// No way of printing an assign shows its assignment, its input or its
// keys, and a refusal of a key names its member and no digit of it.
func TestNoAssignPrintsItsAssignmentInputOrKeys(t *testing.T) {
	line, assign := validAssign(t)
	var hexes []string
	for _, k := range []macenvelope.Key{assign.Keys.Call, assign.Keys.Seal} {
		hexes = append(hexes, string(k.AppendHex(nil))[:16])
	}
	secrets := append(hexes, assign.Assignment[:24], string(assign.Input[:8]), base64.StdEncoding.EncodeToString(assign.Input)[:12])
	for _, verb := range []string{"%v", "%+v", "%#v", "%s", "%q", "%x", "%X", "%d"} {
		for _, v := range []any{assign, &assign, []Message{assign}, map[string]Assign{"a": assign}} {
			got := fmt.Sprintf(verb, v)
			for _, s := range secrets {
				if strings.Contains(got, s) {
					t.Errorf("%s of %T prints %q", verb, v, got)
				}
			}
			if strings.Count(got, "Key(..)") != 2 {
				t.Errorf("%s of %T prints %q", verb, v, got)
			}
		}
	}
	bad := strings.Replace(line, hexes[0], strings.ToUpper(hexes[0]), 1)
	_, err := Decode([]byte(bad))
	if refusal(err) != (Refusal{InvalidField, "keys.call"}) || strings.Contains(strings.ToLower(err.Error()), hexes[0]) {
		t.Errorf("a refusal of a key: %v", err)
	}
}

// A line's unknown members are refused by the first of their names,
// whatever order a map gives them.
func TestAnUnknownMemberIsTheFirstByName(t *testing.T) {
	for range 20 {
		_, err := Decode([]byte(`{"v":1,"type":"exit","runner":"run_1","open":[],"z":1,"b":1,"y":1,"a":1}`))
		if refusal(err) != (Refusal{UnknownField, "a"}) {
			t.Fatalf("%v", err)
		}
	}
}
