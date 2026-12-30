// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runnerwire

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"sort"
	"strings"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/wire/hostapi"
	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/network"
	"github.com/cyfr/locus/keeper/internal/wire/pinned"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// RelayVersion is the version every relay frame carries as v.
const RelayVersion = 2

const (
	// MaxBodyBytes is the most bytes a body carries, decoded: the host
	// API's answer bound.
	MaxBodyBytes = hostapi.MaxAnswerBytes
	// MaxPieceBytes is the most of a host call's answer that one host_answer
	// carries: a service hands an answer on as it comes, and holds no more of
	// it than that.
	MaxPieceBytes = 64 << 10
	// MaxFrameBytes is the most bytes a frame's JSON spans, its length
	// prefix excluded: the largest body in base64 and, beside it, the
	// envelope and a fetch's head, whose own bounds keep them under the
	// margin.
	MaxFrameBytes = 8 << 20
	// InitialCredit is the credit a fetch starts with, 1 MiB, the most of a
	// fetch's body its runner holds unread beside its head
	// (Prima.RunnerRelay.initial_credit/0).
	InitialCredit = 1 << 20
	// MaxHeaders, MaxHeaderNameBytes and MaxHeaderValueBytes bound a
	// fetch's head, its request's and its answer's: Prima.AttachedRequest's
	// bounds, wherever a head travels.
	MaxHeaders          = 128
	MaxHeaderNameBytes  = 256
	MaxHeaderValueBytes = 8192
	// MaxPathBytes is the longest path and query a pinned fetch names.
	MaxPathBytes = 8192
	// MaxURLBytes is the longest URL an attached fetch names
	// (Prima.AttachedRequest.max_url_bytes/0).
	MaxURLBytes = 8192
	// MaxCalls is the most host calls of a runner a service carries
	// unanswered at once, and MaxFetches the most fetches open, each until
	// its fetch_end, read or not. The service closes the channel for the
	// one past either (too_many_calls, too_many_fetches); a runner refuses
	// its guest rather than send it.
	MaxCalls   = 64
	MaxFetches = 16
	// MaxCallDepth is the deepest a host call's body nests, the body itself
	// the first, that the service reads (Prima.RunnerRelay.max_call_depth/0):
	// a guest's output sits three levels into complete's body, so it may nest
	// to one level under MaxInputDepth, and no other part of a guest's
	// document a call carries sits deeper. CYFR reads a body of any depth;
	// the service closes the channel for one deeper (malformed_call), so no
	// body recurses its reader without end.
	MaxCallDepth = MaxInputDepth + 2
)

// Kind is a relay frame's kind.
type Kind string

const (
	// KindHostCall is a runner's host call, signed and sealed under the
	// attempt's keys, which the service verifies, posts unchanged to the
	// member the attempt's assignment names and answers.
	KindHostCall Kind = "host_call"
	// KindHostAnswer is CYFR's answer to the call Re as it comes: its first
	// piece carries the Status, each says how many bytes are Left after it,
	// and with none left the answer is whole. One with a status 0 and no Body
	// says that no answer reached the service, or no more of it does.
	KindHostAnswer Kind = "host_answer"
	// KindFetch is a guest's request: pinned, naming a pin CYFR granted
	// the frame's attempt, or attached, naming the Connection it is made
	// on, which the service posts to CYFR as an attached_fetch call.
	KindFetch Kind = "fetch"
	// KindFetchChunk is the next bytes of the pinned fetch Re's answer
	// body, its first carrying the answer's status and headers.
	KindFetchChunk Kind = "fetch_chunk"
	// KindFetchMore asks the runner for the next piece of the pinned fetch Re's
	// body, once the service took the last.
	KindFetchMore Kind = "fetch_more"
	// KindFetchBody is that piece.
	KindFetchBody Kind = "fetch_body"
	// KindFetchEnd ends the fetch Re: Error "" for an answer delivered
	// whole, else a code saying why it ended early.
	KindFetchEnd Kind = "fetch_end"
	// KindCredit grants the fetch Re Bytes more of its answer.
	KindCredit Kind = "credit"
	// KindClose closes the channel for Reason, a code.
	KindClose Kind = "close"
	// KindAttachedFrame is one frame of the attached fetch Re's answer as
	// CYFR sealed it, its kind byte and sealed value, relayed unopened in pieces.
	KindAttachedFrame Kind = "attached_frame"
	// KindAttachedRefusal is CYFR's refusal of the attached fetch Re
	// before admitting it: the attached_fetch call's signed header as
	// posted, with the first piece, and its sealed answer as received.
	KindAttachedRefusal Kind = "attached_refusal"
)

// Kinds are the frame kinds in the order Prima.RunnerRelay documents
// them, a fresh list each call.
func Kinds() []Kind {
	return []Kind{KindHostCall, KindHostAnswer, KindFetch, KindFetchChunk, KindFetchEnd, KindCredit, KindClose,
		KindAttachedFrame, KindAttachedRefusal, KindFetchMore, KindFetchBody}
}

// Sender is the side that sends a frame of kind k, Either for a close;
// "" for no kind.
func (k Kind) Sender() Side { return kinds[k].sender }

// Ops are the host API callbacks a host_call names
// (Prima.RunnerRelay.ops/0): every callback but attached_fetch, which a
// service posts for an attached fetch, and the service's own reports,
// runner_exited and report_events; a fresh list each call.
func Ops() []string {
	return []string{"attach", "renew", "complete", "fail", "push_deltas", "oauth_token", "take_rate",
		"fetch_artifact", "storage", "admit_child", "tool_call", "record_denial", "release_child", "egress_pin",
		"question_ask", "question_wait", "secret_get"}
}

// Purposes are the purposes an attached fetch names
// (Prima.AttachedRequest.purposes/0), a fresh list each call.
func Purposes() []string { return []string{"fetch", "stream"} }

// Frame is one relay frame: its Kind, the Attempt it acts for, its Seq,
// and its kind's members, each named for the member it is; a member its
// kind does not carry is its zero value. Bodies are their bytes. A Seq is
// Decode's: Encode numbers each frame itself and reads none.
//
// Where a member may be null, its zero value is null: a Status of 0, an
// Error of "", and a fetch_chunk's Headers nil, where a first chunk's are
// a list, empty or not. A fetch is an attached fetch when it names a
// Connection, and a pinned fetch otherwise.
type Frame struct {
	Kind    Kind
	Attempt string
	Seq     uint64

	// Op, Header and Body are a host_call's; Header and Body an
	// attached_refusal's too, and Body every kind's that carries one.
	Op     string
	Header string
	Body   []byte

	// Re is the call or fetch an answer, an end or a credit is for.
	Re      uint64
	Status  int
	Headers [][2]string

	// Pin and Path are a pinned fetch's; CallID, AskNo, Connection,
	// Purpose and URL an attached fetch's; Method either's.
	Pin        string
	Method     string
	Path       string
	CallID     string
	AskNo      uint64
	Connection string
	Purpose    string
	URL        string

	// Left is how many bytes come after this piece of a host_answer's, an
	// attached_frame's, an attached_refusal's or a pinned fetch's body.
	Left   uint64
	Error  string
	Bytes  uint64
	Reason string
	Frame  []byte
}

// String is the frame's kind, attempt, seq and members, with its signed
// header, body, attached frame, path and URL as their sizes and its
// headers as their count.
func (f Frame) String() string {
	var b strings.Builder
	fmt.Fprintf(&b, "%s{attempt %q seq %d", f.Kind, f.Attempt, f.Seq)
	for _, m := range f.members() {
		switch v := get(f.field(m.name)).(type) {
		case string:
			if m.value == signedHeaderValue || m.value == pathValue || m.value == urlValue {
				fmt.Fprintf(&b, ", %s %d bytes", m.name, len(v))
			} else {
				fmt.Fprintf(&b, ", %s %q", m.name, v)
			}
		case []byte:
			fmt.Fprintf(&b, ", %s %d bytes", m.name, len(v))
		case [][2]string:
			fmt.Fprintf(&b, ", %s %d", m.name, len(v))
		default:
			fmt.Fprintf(&b, ", %s %d", m.name, v)
		}
	}
	b.WriteString("}")
	return b.String()
}

// Format writes String under every verb.
func (f Frame) Format(s fmt.State, _ rune) { io.WriteString(s, f.String()) }

// relayValue is the type of a frame's member, as Prima.RunnerRelay's
// member types name them.
type relayValue int

const (
	attemptValue relayValue = iota
	seqValue
	opValue
	signedHeaderValue
	bodyValue
	statusValue
	leftValue
	pieceValue
	headersValue
	pinValue
	methodValue
	pathValue
	callIDValue
	askNoValue
	connectionValue
	purposeValue
	urlValue
	codeValue
	creditValue
	frameValue
)

type relayMember struct {
	name     string
	value    relayValue
	nullable bool
}

type kindSpec struct {
	sender  Side
	members []relayMember
}

// kinds are each kind's sender and members in wire order, after v,
// attempt, seq and kind; a fetch's are a pinned fetch's.
var kinds = map[Kind]kindSpec{
	KindHostCall: {Runner, []relayMember{{"op", opValue, false}, {"header", signedHeaderValue, false}, {"body", bodyValue, false}}},
	KindHostAnswer: {Service, []relayMember{{"re", seqValue, false}, {"status", statusValue, true},
		{"left", leftValue, false}, {"body", pieceValue, false}}},
	KindFetch: {Runner, []relayMember{{"pin", pinValue, false}, {"method", methodValue, false}, {"path", pathValue, false},
		{"headers", headersValue, false}, {"left", leftValue, false}, {"body", pieceValue, false}}},
	KindFetchChunk: {Service, []relayMember{{"re", seqValue, false}, {"status", statusValue, true},
		{"headers", headersValue, true}, {"body", bodyValue, false}}},
	KindFetchEnd:      {Service, []relayMember{{"re", seqValue, false}, {"error", codeValue, true}}},
	KindCredit:        {Runner, []relayMember{{"re", seqValue, false}, {"bytes", creditValue, false}}},
	KindClose:         {Either, []relayMember{{"reason", codeValue, false}}},
	KindAttachedFrame: {Service, []relayMember{{"re", seqValue, false}, {"left", leftValue, false}, {"frame", frameValue, false}}},
	KindAttachedRefusal: {Service, []relayMember{{"re", seqValue, false}, {"header", signedHeaderValue, true},
		{"left", leftValue, false}, {"body", pieceValue, false}}},
	KindFetchMore: {Service, []relayMember{{"re", seqValue, false}}},
	KindFetchBody: {Runner, []relayMember{{"re", seqValue, false}, {"left", leftValue, false}, {"body", pieceValue, false}}},
}

// attachedFetch is a fetch's other shape, one naming a connection.
var attachedFetch = []relayMember{{"call_id", callIDValue, false}, {"ask_no", askNoValue, false},
	{"connection", connectionValue, false}, {"purpose", purposeValue, false}, {"method", methodValue, false},
	{"url", urlValue, false}, {"headers", headersValue, false}, {"body", bodyValue, false}}

// envelope are the members every frame carries before its kind's.
var envelope = []relayMember{{"attempt", attemptValue, false}, {"seq", seqValue, false}}

// memberNames are every kind's members, in the order of their names'
// bytes, as an encoder names the first a frame carries beside its kind's.
var memberNames = func() []string {
	seen := map[string]bool{}
	for _, spec := range kinds {
		for _, m := range spec.members {
			seen[m.name] = true
		}
	}
	for _, m := range attachedFetch {
		seen[m.name] = true
	}
	names := make([]string, 0, len(seen))
	for name := range seen {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}()

// members are the members of f's kind, of its fetch's shape.
func (f *Frame) members() []relayMember {
	if f.Kind == KindFetch && f.Connection != "" {
		return attachedFetch
	}
	return kinds[f.Kind].members
}

// field is the field of f that holds the member name.
func (f *Frame) field(name string) any {
	switch name {
	case "attempt":
		return &f.Attempt
	case "seq":
		return &f.Seq
	case "op":
		return &f.Op
	case "header":
		return &f.Header
	case "body":
		return &f.Body
	case "re":
		return &f.Re
	case "status":
		return &f.Status
	case "left":
		return &f.Left
	case "headers":
		return &f.Headers
	case "pin":
		return &f.Pin
	case "method":
		return &f.Method
	case "path":
		return &f.Path
	case "call_id":
		return &f.CallID
	case "ask_no":
		return &f.AskNo
	case "connection":
		return &f.Connection
	case "purpose":
		return &f.Purpose
	case "url":
		return &f.URL
	case "error":
		return &f.Error
	case "bytes":
		return &f.Bytes
	case "reason":
		return &f.Reason
	case "frame":
		return &f.Frame
	}
	return nil
}

func get(field any) any {
	switch p := field.(type) {
	case *string:
		return *p
	case *uint64:
		return *p
	case *int:
		return *p
	case *[]byte:
		return *p
	case *[][2]string:
		return *p
	}
	return nil
}

// set holds a read value in field; null leaves it zero.
func set(field, v any) {
	if v == nil {
		return
	}
	switch p := field.(type) {
	case *string:
		*p = v.(string)
	case *uint64:
		*p = v.(uint64)
	case *int:
		*p = v.(int)
	case *[]byte:
		*p = v.([]byte)
	case *[][2]string:
		*p = v.([][2]string)
	}
}

func zero(field any) bool {
	switch v := get(field).(type) {
	case string:
		return v == ""
	case uint64:
		return v == 0
	case int:
		return v == 0
	case []byte:
		return len(v) == 0
	case [][2]string:
		return len(v) == 0
	}
	return true
}

// Channel is one side's view of a relay channel: the attempts it carries,
// the frames each direction has numbered, the host calls not answered whole,
// by seq, and the fetches open, by seq, each with its credit. Encode numbers
// what the side sends and Decode checks what it receives against the same
// state. A Channel is one goroutine's.
type Channel struct {
	side     Side
	attempts map[string]bool
	sent     uint64
	received uint64
	calls    map[uint64]callState
	fetches  map[uint64]fetchState
}

// callState is a host call whose answer is not whole: answered once its status
// came, when left bytes of it are to come.
type callState struct {
	attempt  string
	answered bool
	left     uint64
}

// fetchState is an open fetch: headed once any of its answer came, refused once any
// of its refusal did, and left what is to come of an attached frame or a refusal that
// began. Of a pinned fetch, sends is what is to come of its body, and asked that the
// service asked for the next piece of it.
type fetchState struct {
	attempt  string
	attached bool
	credit   uint64
	headed   bool
	refused  bool
	left     uint64
	sends    uint64
	asked    bool
}

// ErrSide is a channel opened on a side that is neither Runner nor
// Service.
var ErrSide = errors.New("a channel's side is runner or service")

// ErrOpen is Rebind's refusal of a channel with a call unanswered or a
// fetch open.
var ErrOpen = errors.New("a call or a fetch is open on the channel")

// NewChannel is the channel as side opens it, carrying the assigned
// attempt (Prima.RunnerRelay.new/2); an attempt that is no id is
// invalid_field attempt.
func NewChannel(side Side, attempt string) (*Channel, error) {
	if side != Runner && side != Service {
		return nil, ErrSide
	}
	if !macenvelope.Text(attempt) {
		return nil, refuse(InvalidField, "attempt")
	}
	return &Channel{side: side, attempts: map[string]bool{attempt: true}, calls: map[uint64]callState{},
		fetches: map[uint64]fetchState{}}, nil
}

// Admit has the channel carry attempt too: another attempt of the
// runner's subtree (Prima.RunnerRelay.admit/2).
func (c *Channel) Admit(attempt string) error {
	if !macenvelope.Text(attempt) {
		return refuse(InvalidField, "attempt")
	}
	c.attempts[attempt] = true
	return nil
}

// Rebind carries the channel to the runner's next assignment, for
// attempt alone: the frames each direction numbered stay counted, so the
// runner's channel, which outlives its assignments, reads on. A channel
// with a call unanswered or a fetch open is ErrOpen, and unchanged.
func (c *Channel) Rebind(attempt string) error {
	if !macenvelope.Text(attempt) {
		return refuse(InvalidField, "attempt")
	}
	if len(c.calls) > 0 || len(c.fetches) > 0 {
		return ErrOpen
	}
	c.attempts = map[string]bool{attempt: true}
	return nil
}

// Credit is what the service may still send of the fetch re's answer,
// and false for a fetch that is not open (Prima.RunnerRelay.credit/2).
func (c *Channel) Credit(re uint64) (uint64, bool) {
	fetch, open := c.fetches[re]
	return fetch.credit, open
}

// Encode is f's bytes as the next frame this side sends, its length and
// its JSON, numbered with the side's next seq (Prima.RunnerRelay.encode/2).
// Its refusal changes nothing: of a kind, unknown_kind or, for one this
// side does not send, wrong_direction; of a member another kind carries,
// unknown_field; of a member outside its type or bound, its attempt
// first, invalid_field; of a frame whose JSON passes MaxFrameBytes,
// frame_too_large. All of those are the caller's own data. A frame the
// channel's state does not take is refused as Decode refuses it:
// unknown_attempt, unknown_reference, wrong_answer, or credit_exceeded
// for a chunk or an attached frame past the fetch's credit, which a
// service sends once the runner grants more.
func (c *Channel) Encode(f Frame) ([]byte, error) {
	spec, known := kinds[f.Kind]
	if !known {
		return nil, refuse(UnknownKind, "")
	}
	if spec.sender != c.side && spec.sender != Either {
		return nil, refuse(WrongDirection, "")
	}
	members := f.members()
	for _, name := range memberNames {
		if !carries(members, name) && !zero(f.field(name)) {
			return nil, refuse(UnknownField, name)
		}
	}
	if !macenvelope.Text(f.Attempt) {
		return nil, refuse(InvalidField, "attempt")
	}
	written := wirejson.Ordered{{Name: "v", Value: RelayVersion}, {Name: "attempt", Value: f.Attempt},
		{Name: "seq", Value: c.sent}, {Name: "kind", Value: string(f.Kind)}}
	for _, m := range members {
		w, ok := writeRelay(m, get(f.field(m.name)))
		if !ok {
			return nil, refuse(InvalidField, m.name)
		}
		written = append(written, wirejson.Member{Name: m.name, Value: w})
	}
	f.Seq = c.sent
	commit, err := c.step(&f)
	if err != nil {
		return nil, err
	}
	json, err := wirejson.Write(written)
	if err != nil {
		// Every value written was checked as Decode reads it.
		return nil, refuse(Malformed, "")
	}
	if len(json) > MaxFrameBytes {
		return nil, refuse(FrameTooLarge, "")
	}
	commit()
	c.sent++
	frame := make([]byte, 4, 4+len(json))
	binary.BigEndian.PutUint32(frame, uint32(len(json)))
	return append(frame, json...), nil
}

func carries(members []relayMember, name string) bool {
	for _, m := range members {
		if m.name == name {
			return true
		}
	}
	return false
}

// Decode is the complete frames at the head of buffer, in order, and the
// bytes after them, which wait for more and are buffer's own; or the
// first reason the channel closes (Prima.RunnerRelay.decode/2), in this
// order: frame_too_large, as soon as a length is in; malformed;
// bad_version; unknown_kind; wrong_direction; the first unknown member by
// name; per member, attempt, seq, then the kind's in order, missing_field,
// wrong_type, invalid_field, or body_too_large for a body past
// MaxBodyBytes; out_of_order; then what the channel's state takes:
// unknown_attempt, unknown_reference, wrong_answer, invalid_field status
// for a chunk's head out of place, and credit_exceeded. A fetch naming a
// connection is an attached fetch, so a pin beside it is an unknown
// member; any other is a pinned fetch, so one without its pin misses it.
// The channel is at fault on a refusal, and nothing after it is read:
// the channel is closed, its state after the frames before the refused
// one not to be read.
func (c *Channel) Decode(buffer []byte) ([]Frame, []byte, error) {
	var frames []Frame
	for len(buffer) >= 4 {
		n := uint64(binary.BigEndian.Uint32(buffer))
		if n > MaxFrameBytes {
			return nil, nil, refuse(FrameTooLarge, "")
		}
		if uint64(len(buffer)-4) < n {
			break
		}
		f, err := c.read(buffer[4 : 4+n])
		if err != nil {
			return nil, nil, err
		}
		commit, err := c.step(&f)
		if err != nil {
			return nil, nil, err
		}
		commit()
		c.received++
		frames = append(frames, f)
		buffer = buffer[4+n:]
	}
	return frames, buffer, nil
}

// Begun is how long the frame's JSON is that buffer begins, once its length is in.
func Begun(buffer []byte) (int, bool) {
	if len(buffer) < 4 {
		return 0, false
	}
	return int(binary.BigEndian.Uint32(buffer)), true
}

func (c *Channel) read(data []byte) (Frame, error) {
	object, err := wirejson.Object(data)
	if err != nil {
		return Frame{}, refuse(Malformed, "")
	}
	if !isVersion(object["v"], RelayVersion) {
		return Frame{}, refuse(BadVersion, "")
	}
	name, _ := object["kind"].(string)
	spec, known := kinds[Kind(name)]
	if !known {
		return Frame{}, refuse(UnknownKind, "")
	}
	if spec.sender == c.side {
		return Frame{}, refuse(WrongDirection, "")
	}
	f := Frame{Kind: Kind(name)}
	members := spec.members
	if _, attached := object["connection"]; f.Kind == KindFetch && attached {
		members = attachedFetch
	}
	members = append(append([]relayMember{}, envelope...), members...)
	declaredHere := func(name string) bool { return name == "v" || name == "kind" || carries(members, name) }
	if name, found := unknown(object, declaredHere); found {
		return Frame{}, refuse(UnknownField, name)
	}
	for _, m := range members {
		v, given := object[m.name]
		if !given {
			return Frame{}, refuse(MissingField, m.name)
		}
		value, err := readRelay(m, v)
		if err != nil {
			return Frame{}, err
		}
		set(f.field(m.name), value)
	}
	if f.Seq != c.received {
		return Frame{}, refuse(OutOfOrder, "")
	}
	return f, nil
}

func readRelay(m relayMember, v any) (any, error) {
	name := m.name
	if m.nullable && v == nil {
		return nil, nil
	}
	switch m.value {
	case seqValue:
		return readInteger(v, name, 0, wirejson.MaxSafeInteger)
	case statusValue:
		// readInteger holds n to 100..599; the conversion keeps its own
		// bound as well, which code scanning reads.
		n, err := readInteger(v, name, 100, 599)
		if err != nil || n > 599 {
			return nil, err
		}
		return int(n), nil
	case creditValue:
		return readInteger(v, name, 1, MaxBodyBytes)
	case leftValue:
		return readInteger(v, name, 0, MaxBodyBytes)
	case askNoValue:
		return readInteger(v, name, 1, wirejson.MaxSafeInteger)
	case headersValue:
		return readHeaders(v, name)
	}
	s, ok := v.(string)
	if !ok {
		return nil, refuse(WrongType, name)
	}
	switch m.value {
	case bodyValue, pieceValue:
		// A text longer than the largest body's base64 is refused before
		// it is decoded.
		most := mostOf(m.value)
		if len(s) > (most+2)/3*4 {
			return nil, refuse(BodyTooLarge, "")
		}
		b, ok := macenvelope.DecodeStd(s)
		switch {
		case !ok:
			return nil, refuse(InvalidField, name)
		case len(b) > most:
			return nil, refuse(BodyTooLarge, "")
		}
		return b, nil
	case frameValue:
		if len(s) > (workerauth.MaxFrameBytes+2)/3*4 {
			return nil, refuse(InvalidField, name)
		}
		b, ok := macenvelope.DecodeStd(s)
		if !ok || len(b) == 0 || len(b) > workerauth.MaxFrameBytes {
			return nil, refuse(InvalidField, name)
		}
		return b, nil
	}
	if !valid(m.value, s) {
		return nil, refuse(InvalidField, name)
	}
	return s, nil
}

// mostOf is the most bytes a body of type t carries.
func mostOf(t relayValue) int {
	if t == pieceValue {
		return MaxPieceBytes
	}
	return MaxBodyBytes
}

func readHeaders(v any, name string) ([][2]string, error) {
	list, ok := v.([]any)
	if !ok {
		return nil, refuse(WrongType, name)
	}
	headers := make([][2]string, 0, len(list))
	for _, item := range list {
		pair, ok := item.([]any)
		if !ok || len(pair) != 2 {
			return nil, refuse(InvalidField, name)
		}
		header, isName := pair[0].(string)
		value, isValue := pair[1].(string)
		if !isName || !isValue {
			return nil, refuse(InvalidField, name)
		}
		headers = append(headers, [2]string{header, value})
	}
	if !validHeaders(headers) {
		return nil, refuse(InvalidField, name)
	}
	return headers, nil
}

// writeRelay is one member's value as its frame carries it, and false
// for a value outside its type or bound.
func writeRelay(m relayMember, v any) (any, bool) {
	switch v := v.(type) {
	case uint64:
		switch m.value {
		case seqValue:
			return v, v <= wirejson.MaxSafeInteger
		case creditValue:
			return v, v >= 1 && v <= MaxBodyBytes
		case leftValue:
			return v, v <= MaxBodyBytes
		case askNoValue:
			return v, v >= 1 && v <= wirejson.MaxSafeInteger
		}
	case int:
		if m.nullable && v == 0 {
			return nil, true
		}
		return v, v >= 100 && v <= 599
	case []byte:
		switch m.value {
		case bodyValue, pieceValue:
			return base64.StdEncoding.EncodeToString(v), len(v) <= mostOf(m.value)
		case frameValue:
			return base64.StdEncoding.EncodeToString(v), len(v) >= 1 && len(v) <= workerauth.MaxFrameBytes
		}
	case [][2]string:
		if m.nullable && v == nil {
			return nil, true
		}
		headers := make([]any, len(v))
		for i, h := range v {
			headers[i] = []string{h[0], h[1]}
		}
		return headers, validHeaders(v)
	case string:
		if m.nullable && v == "" {
			return nil, true
		}
		return v, valid(m.value, v)
	}
	return nil, false
}

// valid is whether s is of the grammar and within the bound of a member
// of type t.
func valid(t relayValue, s string) bool {
	switch t {
	case attemptValue:
		return macenvelope.Text(s)
	case opValue:
		return word(Ops(), s)
	case signedHeaderValue:
		return len(s) <= workerauth.MaxCallHeaderBytes && printable(s, 0x20, 0x7e)
	case pinValue:
		return pinned.ValidID(s)
	case methodValue:
		return word(network.Methods(), s)
	case pathValue:
		return len(s) <= MaxPathBytes && strings.HasPrefix(s, "/") && (s == "/" || printable(s[1:], 0x21, 0x7e))
	case callIDValue:
		return validCallID(s)
	case connectionValue:
		return codeLike(s, 31, "-_")
	case purposeValue:
		return word(Purposes(), s)
	case urlValue:
		if len(s) > MaxURLBytes || !printable(s, 0x21, 0x7e) {
			return false
		}
		_, ok := network.ParseURL(s)
		return ok
	case codeValue:
		return codeLike(s, 63, "_")
	}
	return false
}

// codeLike is whether s is a lowercase letter, then up to most lowercase
// letters, digits or bytes of also: a code's grammar with "_", a
// connection's, a need name, with "-_".
func codeLike(s string, most int, also string) bool {
	if s == "" || len(s) > most+1 || s[0] < 'a' || s[0] > 'z' {
		return false
	}
	for i := 1; i < len(s); i++ {
		c := s[i]
		if (c < 'a' || c > 'z') && (c < '0' || c > '9') && strings.IndexByte(also, c) < 0 {
			return false
		}
	}
	return true
}

// validCallID is whether s is a call id (Prima.AttachedRequest's
// valid_call_id?/1): 16 bytes as unpadded base64url, spelled exactly as
// encoding those bytes spells them.
func validCallID(s string) bool {
	if len(s) != 22 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' && c != '_' {
			return false
		}
	}
	b, ok := macenvelope.DecodeURL(s)
	return ok && len(b) == 16 && macenvelope.EncodeURL(b) == s
}

// validHeaders is whether headers are a head: at most MaxHeaders, each a
// token of at most MaxHeaderNameBytes and a value of at most
// MaxHeaderValueBytes of UTF-8 without a control character but tab.
func validHeaders(headers [][2]string) bool {
	if len(headers) > MaxHeaders {
		return false
	}
	for _, h := range headers {
		if len(h[0]) > MaxHeaderNameBytes || !token(h[0]) || len(h[1]) > MaxHeaderValueBytes || !headerValue(h[1]) {
			return false
		}
	}
	return true
}

func token(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') && (c < '0' || c > '9') && strings.IndexByte("!#$%&'*+-.^_`|~", c) < 0 {
			return false
		}
	}
	return true
}

func headerValue(s string) bool {
	if !utf8.ValidString(s) {
		return false
	}
	for i := 0; i < len(s); i++ {
		if c := s[i]; (c < 0x20 && c != '\t') || c == 0x7f {
			return false
		}
	}
	return true
}

// step is f's effect on the channel, the same whichever side sent it, to
// apply once the frame is sent or read, or the refusal of it: a call or a
// fetch opens, a piece of a fetch's body is asked for and comes, an answer's last piece
// or an end closes what it names, a chunk or an
// attached frame's piece spends its fetch's credit, and a credit grants more.
func (c *Channel) step(f *Frame) (func(), error) {
	if !c.attempts[f.Attempt] {
		return nil, refuse(UnknownAttempt, "")
	}
	switch f.Kind {
	case KindHostCall:
		return func() { c.calls[f.Seq] = callState{attempt: f.Attempt} }, nil
	case KindHostAnswer:
		return c.answer(f)
	case KindFetch:
		if f.Connection == "" && uint64(len(f.Body))+f.Left > MaxBodyBytes {
			return nil, refuse(InvalidField, "left")
		}
		fetch := fetchState{attempt: f.Attempt, attached: f.Connection != "", credit: InitialCredit, sends: f.Left}
		return func() { c.fetches[f.Seq] = fetch }, nil
	case KindClose:
		return func() {}, nil
	}
	fetch, err := c.open(f)
	if err != nil {
		return nil, err
	}
	switch f.Kind {
	case KindFetchChunk:
		// A pinned fetch's first chunk carries the answer's status and
		// headers, and no later one does.
		head := f.Status != 0 && f.Headers != nil
		switch {
		case fetch.attached:
			return nil, refuse(WrongAnswer, "")
		case fetch.headed && (f.Status != 0 || f.Headers != nil), !fetch.headed && !head:
			return nil, refuse(InvalidField, "status")
		case uint64(len(f.Body)) > fetch.credit:
			return nil, refuse(CreditExceeded, "")
		}
		fetch.credit -= uint64(len(f.Body))
		fetch.headed = true
	case KindFetchEnd:
		return func() { delete(c.fetches, f.Re) }, nil
	case KindFetchMore:
		if fetch.sends == 0 || fetch.asked {
			return nil, refuse(WrongAnswer, "")
		}
		fetch.asked = true
	case KindFetchBody:
		// A piece comes once it was asked for, and goes on with the body.
		switch {
		case !fetch.asked:
			return nil, refuse(WrongAnswer, "")
		case len(f.Body) == 0, uint64(len(f.Body))+f.Left != fetch.sends:
			return nil, refuse(InvalidField, "left")
		}
		fetch.sends, fetch.asked = f.Left, false
	case KindCredit:
		fetch.credit = min(fetch.credit+f.Bytes, wirejson.MaxSafeInteger)
	case KindAttachedFrame:
		// An attached fetch's frames come after no refusal.
		switch {
		case !fetch.attached, fetch.refused:
			return nil, refuse(WrongAnswer, "")
		case !fetch.goesOn(uint64(len(f.Frame)), f.Left, 2, workerauth.MaxFrameBytes):
			return nil, refuse(InvalidField, "left")
		case uint64(len(f.Frame)) > fetch.credit:
			return nil, refuse(CreditExceeded, "")
		}
		fetch.credit -= uint64(len(f.Frame))
		fetch.headed, fetch.left = true, f.Left
	case KindAttachedRefusal:
		// A refusal comes before any frame, and no frame follows it.
		began := fetch.left > 0
		switch {
		case !fetch.attached, fetch.headed, fetch.refused && !began:
			return nil, refuse(WrongAnswer, "")
		case (f.Header == "") != began:
			return nil, refuse(InvalidField, "header")
		case !fetch.goesOn(uint64(len(f.Body)), f.Left, 1, MaxBodyBytes):
			return nil, refuse(InvalidField, "left")
		}
		fetch.refused, fetch.left = true, f.Left
	}
	return func() { c.fetches[f.Re] = fetch }, nil
}

// goesOn is whether a piece of n bytes that leaves left goes on with what began, or
// begins what has from least to most in all.
func (f fetchState) goesOn(n, left, least, most uint64) bool {
	if n == 0 {
		return false
	}
	if f.left > 0 {
		return n+left == f.left
	}
	return n+left >= least && n+left <= most
}

// answer is step for a host_answer.
func (c *Channel) answer(f *Frame) (func(), error) {
	call, open := c.calls[f.Re]
	n := uint64(len(f.Body))
	switch {
	case !open:
		return nil, refuse(UnknownReference, "")
	case call.attempt != f.Attempt:
		return nil, refuse(UnknownAttempt, "")
	case f.Status == 0 && n == 0:
		// No more of it comes, or none came.
		if f.Left != 0 {
			return nil, refuse(InvalidField, "left")
		}
	case (f.Status != 0) == call.answered:
		return nil, refuse(InvalidField, "status")
	case !call.answered && n+f.Left > MaxBodyBytes, call.answered && n+f.Left != call.left:
		return nil, refuse(InvalidField, "left")
	}
	if f.Left == 0 {
		return func() { delete(c.calls, f.Re) }, nil
	}
	call.answered, call.left = true, f.Left
	return func() { c.calls[f.Re] = call }, nil
}

// open is the open fetch f answers.
func (c *Channel) open(f *Frame) (fetchState, error) {
	fetch, open := c.fetches[f.Re]
	switch {
	case !open:
		return fetchState{}, refuse(UnknownReference, "")
	case fetch.attempt != f.Attempt:
		return fetchState{}, refuse(UnknownAttempt, "")
	}
	return fetch, nil
}

// Code is a code a fetch_end or a close names, with what it means.
type Code struct{ Code, Why string }

// FetchEndCodes are every code a service ends a fetch with, in order,
// each with what it means (Prima.RunnerRelay.fetch_end_codes/0): a fetch
// naming another code ended for the transport's own failure after the
// request was sent, which that code names. A fresh list each call.
func FetchEndCodes() []Code {
	codes := []Code{
		{"timeout", "the attempt's deadline or the node's timeout passed before the answer ended"},
		{"connect_timeout", "the pinned address was not connected to in time"},
		{"rate_limited", "the node's rate is exhausted"},
		{"method_blocked", "the method is outside the edge's egress methods"},
		{"scheme_blocked", "the scheme is outside the edge's egress schemes"},
		{"domain_blocked", "the host is outside the edge's egress domains"},
		{"invalid_request", "a header frames or routes the request or overrides its method or target"},
		{"request_too_large", "the body, URL and headers pass the node's max_request_size"},
		{"response_too_large", "the answer passed the node's max_response_size"},
		{"private_ip_blocked", "the pinned address is a metadata address"},
		{"http_error", "the request failed after it was sent"},
		{"fetch_failed", "the service's worker for the fetch ended without an end"},
		{"refused", "CYFR refused the attached request before admitting it (its attached_refusal)"},
		{"bad_frame", "CYFR's attached answer does not read"},
		{"lost", "CYFR did not answer the attached request as admitted"},
		{"uncertain", "no answer to the attached request reached the service"},
	}
	for _, why := range pinWhys() {
		codes = append(codes, Code{"pin_" + why, "the service's own ask for the fetch's pin was answered " + why})
	}
	return codes
}

// pinWhys are why a service's ask for a fetch's pin got none: a refusal
// CYFR answered (pinned.Refusals), or the service's own reading of the
// answer.
func pinWhys() []string {
	return append(pinned.Refusals(), "unavailable", "lost", "elsewhere", "expired")
}

// CloseCodes are every code a channel closes with, in order, each with
// what it means (Prima.RunnerRelay.close_codes/0): the decoder's
// refusals, the end of the channel's work, and a service's own refusals
// of a runner's frame. A fresh list each call.
func CloseCodes() []Code {
	return []Code{
		{string(FrameTooLarge), "a frame's length is past max_frame_bytes"},
		{string(Malformed), "a frame is no JSON object, or a member is missing, of another type or invalid"},
		{string(BadVersion), "a frame's v is not the version"},
		{string(UnknownKind), "a frame's kind is none of the nine"},
		{string(WrongDirection), "a frame of a kind its sender does not send"},
		{string(BodyTooLarge), "a body past max_body_bytes, or an answer's piece past max_piece_bytes"},
		{string(OutOfOrder), "a seq other than the next"},
		{string(UnknownAttempt), "an attempt the channel does not carry"},
		{string(UnknownReference), "an re naming no call left to answer or open fetch"},
		{string(WrongAnswer), "an answer its fetch does not take"},
		{string(CreditExceeded), "a chunk or frame past its fetch's credit"},
		{string(Done), "the channel's work is over"},
		{string(TakeRate), "a runner's take_rate, which is the service's own call"},
		{string(TooManyCalls), "a host call past max_calls unanswered"},
		{string(TooManyFetches), "a fetch past max_fetches open"},
		{string(UnknownPin), "a pinned fetch naming a pin the service holds none of"},
		{string(AttemptMismatch), "a host call's header naming another attempt"},
		{string(RunnerMismatch), "a host call's header naming another runner"},
		{string(BootMismatch), "a host call's header naming another boot"},
		{string(MemberMismatch), "a host call's header naming another member"},
		{string(UnknownVersion), "a host call's header of another version"},
		{string(OutsideWindow), "a host call's header outside the window"},
		{string(BadMAC), "a host call's header or body that does not verify"},
		{string(MalformedCall), "a host call's body that does not open as its operation"},
		{string(RequestTooLarge), "an emitted event past the node's max_request_size"},
	}
}

// CloseCode is the code a close carries for r (Prima.RunnerRelay's
// close_code/1): its reason's own name, or malformed for a refusal of a
// member; false for a reason no channel closes with.
func CloseCode(r Refusal) (string, bool) {
	if r.Reason.names() {
		return string(Malformed), true
	}
	for _, c := range CloseCodes() {
		if c.Code == string(r.Reason) {
			return c.Code, true
		}
	}
	return "", false
}

// PinCode is the code a service ends a fetch with when its own ask for
// the fetch's pin got none, for why (Prima.RunnerRelay.pin_code/1): a
// refusal pinned.Refusals names, unavailable or lost (CYFR's answer),
// elsewhere (a pin naming another target than the request's) or expired
// (the runner's pin past its expires_at when its fetch arrived). Any
// other why is a lost answer, pin_lost.
func PinCode(why string) string {
	if word(pinWhys(), why) {
		return "pin_" + why
	}
	return "pin_lost"
}

// PinWhy is the why PinCode names code for, and false for another code.
func PinWhy(code string) (string, bool) {
	why, isPin := strings.CutPrefix(code, "pin_")
	return why, isPin && word(pinWhys(), why)
}
