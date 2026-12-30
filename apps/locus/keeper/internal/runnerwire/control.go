// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package runnerwire

import (
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"unicode/utf8"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/recipient"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
	"github.com/cyfr/locus/keeper/internal/wire/workerauth"
)

// ControlVersion is the version every control line carries as v.
const ControlVersion = 1

const (
	// MaxLineBytes is the most bytes a control line spans before its
	// newline: the largest input in base64, with room beside it for the
	// assignment token and the keys.
	MaxLineBytes = 16 << 20
	// MaxInputBytes is the most input bytes an assign carries, decoded:
	// the platform ceiling on an execution's input
	// (Prima.Limits.Ceiling's max_request_size), above which CYFR admits
	// none.
	MaxInputBytes = 10 << 20
	// MaxOpen is the most attempts an exit lists as open, so that the
	// runner_exited report it becomes fits a host call's body.
	MaxOpen = 1024
	// MaxEventLineBytes is the most bytes an event's line spans before its
	// newline.
	MaxEventLineBytes = 4096
	// MaxEventStringBytes is the most bytes a metadata string of an event
	// holds. Encode cuts a longer one.
	MaxEventStringBytes = 256
	// EventBurst is the most events of one runner its service forwards at
	// once: the budget starts full and each event forwarded takes one,
	// one budget for all of a runner's attempts. The runner spends the
	// same budget before it writes an event.
	EventBurst = 256
	// EventsPerSecond is how many events the budget regains a second, up
	// to EventBurst.
	EventsPerSecond = 128
)

// Type is a control message's type as its line names it.
type Type string

const (
	TypeAssign      Type = "assign"
	TypeCancelChild Type = "cancel_child"
	TypeVouched     Type = "vouched"
	TypeChild       Type = "child"
	TypeRecipient   Type = "recipient"
	TypeComplete    Type = "complete"
	TypeExit        Type = "exit"
	TypeEvent       Type = "event"
)

// Types are the message types in the order Prima.RunnerControl documents
// them, a fresh list each call.
func Types() []Type {
	return []Type{TypeAssign, TypeCancelChild, TypeVouched, TypeChild, TypeRecipient, TypeComplete, TypeExit, TypeEvent}
}

// Sender is the side that sends a message of type t: the service an
// assign, a cancel_child and a vouched, the runner the rest; "" for no type.
func (t Type) Sender() Side {
	switch t {
	case TypeAssign, TypeCancelChild, TypeVouched:
		return Service
	case TypeChild, TypeRecipient, TypeComplete, TypeExit, TypeEvent:
		return Runner
	}
	return ""
}

// Message is one control message: an Assign, CancelChild, Vouched, Child,
// Recipient, Complete, Exit or Event, taken and given by value.
type Message interface {
	Type() Type
	control()
}

// Assign runs a subtree: its signed assignment (Prima.Assignment's token,
// opaque here), the execution's input bytes, which the assignment's
// input_digest binds, and the attempt's keys as the service opened them.
// The runner takes one assignment at a time; the next follows its
// Complete.
type Assign struct {
	Assignment string
	Input      []byte
	Keys       workerauth.AttemptKeys
}

// CancelChild ends the child ExecutionID of the runner's subtree. A
// cancel for a child the runner does not run is ignored.
type CancelChild struct{ ExecutionID string }

// Child says the runner started the child ExecutionID of its subtree,
// whose attempt is Attempt, so a kill of it reaches that runner.
type Child struct{ ExecutionID, Attempt string }

// Recipient asks the service to vouch for PublicKey, the public half of the key
// pair the runner drew for Attempt, an attempt of its subtree whose guest asks for
// a credential's value: an uncompressed point of P-256 in base64url. The private
// half stays in the runner.
type Recipient struct{ ExecutionID, Attempt, PublicKey string }

// Vouched is the service's answer to a Recipient: the Locus's signature, in
// base64url, that the key it named is that attempt's (recipient.RunnerStatement).
// One that is not answered was not the runner's to ask.
type Vouched struct{ ExecutionID, Attempt, Signature string }

// Complete says the subtree rooted at ExecutionID is closed with CYFR.
// Clean is whether every reagent call returned on its own, so the
// runner may take another assignment for the same athanor; a runner that
// is not clean is ended and never reused.
type Complete struct {
	ExecutionID string
	Clean       bool
}

// Exit is a runner's last frame before its process ends: the Runner id
// it presented in its host calls and the attempts still Open, which the
// service reports as runner_exited.
type Exit struct {
	Runner string
	Open   []string
}

// Event is one operator event the runner observed, for its service to
// forward to CYFR: its Name on the roster, and its Measurements and
// Metadata with exactly the members the roster gives that name. A
// metadata value is a string, a uint64 or nil, as its member's type takes
// it.
type Event struct {
	Name         string
	Measurements map[string]uint64
	Metadata     map[string]any
}

func (Assign) Type() Type      { return TypeAssign }
func (CancelChild) Type() Type { return TypeCancelChild }
func (Vouched) Type() Type     { return TypeVouched }
func (Child) Type() Type       { return TypeChild }
func (Recipient) Type() Type   { return TypeRecipient }
func (Complete) Type() Type    { return TypeComplete }
func (Exit) Type() Type        { return TypeExit }
func (Event) Type() Type       { return TypeEvent }

func (Assign) control()      {}
func (CancelChild) control() {}
func (Vouched) control()     {}
func (Child) control()       {}
func (Recipient) control()   {}
func (Complete) control()    {}
func (Exit) control()        {}
func (Event) control()       {}

// String is the assign with its assignment and input as their sizes and
// its keys redacted.
func (a Assign) String() string {
	return fmt.Sprintf("assign{assignment %d bytes, input %d bytes, attempt %v, call %v, seal %v}",
		len(a.Assignment), len(a.Input), a.Keys.Attempt, a.Keys.Call, a.Keys.Seal)
}

// Format writes String under every verb.
func (a Assign) Format(f fmt.State, _ rune) { io.WriteString(f, a.String()) }

// Executions are the executions the event names: its execution_id and
// its parent_execution_id, where its roster entry carries them. A service
// forwards an event only when each is of the subtree its runner holds or
// held last, and one that names none only while the runner holds a
// subtree.
func (e Event) Executions() []string {
	var ids []string
	for _, name := range []string{"execution_id", "parent_execution_id"} {
		if id, ok := e.Metadata[name].(string); ok {
			ids = append(ids, id)
		}
	}
	return ids
}

// MemberKind is the kind of value a member of an event's measurements or
// metadata takes.
type MemberKind int

const (
	// MemberInteger is an integer, 0 to 2^53 − 1.
	MemberInteger MemberKind = iota + 1
	// MemberString is UTF-8 of at most MaxEventStringBytes bytes.
	MemberString
	// MemberOneOf is a status word of its Words or, where HTTPStatus, an
	// HTTP status, 100 to 599.
	MemberOneOf
)

// MemberType is a roster member's type.
type MemberType struct {
	Kind       MemberKind
	Words      []string
	HTTPStatus bool
}

// EventMember is one member of an event's measurements or metadata.
type EventMember struct {
	Name string
	Type MemberType
}

// EventEntry is one event of the roster: its name, the event's suffix
// joined with dots, and its members in wire order.
type EventEntry struct {
	Name         string
	Measurements []EventMember
	Metadata     []EventMember
}

func integerMember(name string) EventMember {
	return EventMember{name, MemberType{Kind: MemberInteger}}
}
func stringMember(name string) EventMember { return EventMember{name, MemberType{Kind: MemberString}} }
func wordMember(name string, words ...string) EventMember {
	return EventMember{name, MemberType{Kind: MemberOneOf, Words: words}}
}

// Roster is every event a runner may send (Prima.RunnerControl's
// event_roster/0), in the catalog's order, a fresh list each call. A
// system_time is microseconds since the epoch, which the integer domain
// holds and nanoseconds pass. invoke.run and invoke.tool are a guest's
// child call and tool call, each from its start to its end, awaited or
// dropped, under the execution that made it.
func Roster() []EventEntry {
	return []EventEntry{
		{"engine.authority_entered", []EventMember{},
			[]EventMember{stringMember("execution_id"), stringMember("reference")}},
		{"http.request", []EventMember{integerMember("duration_ms"), integerMember("system_time")},
			[]EventMember{stringMember("entry_ref"), stringMember("method"), stringMember("hostname"),
				{"status", MemberType{Kind: MemberOneOf, Words: []string{"response_too_large", "timeout", "error"}, HTTPStatus: true}}}},
		{"storage.call", []EventMember{integerMember("duration_ms")},
			[]EventMember{stringMember("entry_ref"), stringMember("action"), wordMember("status", "ok", "error")}},
		{"invoke.run", []EventMember{integerMember("duration_ms")}, []EventMember{stringMember("parent_execution_id")}},
		{"invoke.tool", []EventMember{integerMember("duration_ms")}, []EventMember{stringMember("parent_execution_id")}},
	}
}

var entries = func() map[string]EventEntry {
	m := map[string]EventEntry{}
	for _, e := range Roster() {
		m[e.Name] = e
	}
	return m
}()

// valueType is the type of a control message's member, as
// Prima.RunnerControl's field types name them.
type valueType int

const (
	// textValue is printable ASCII without spaces, of any length the line
	// allows: the assignment token.
	textValue valueType = iota
	// idValue is 1 to 256 bytes of it (macenvelope.Text).
	idValue
	// keyValue is 32 bytes, 64 lowercase hex digits on the line.
	keyValue
	// publicKeyValue and signatureValue are a recipient's key and the word for
	// it (package recipient), each in base64url.
	publicKeyValue
	signatureValue
	integerValue
	// inputValue is standard base64 with padding, at most MaxInputBytes
	// decoded.
	inputValue
	booleanValue
	// nameValue is an event name on the roster.
	nameValue
	// idsValue is a list of at most MaxOpen ids.
	idsValue
	objectValue
	// measurementsValue and metadataValue are objects of the roster's
	// members for the event name read before them.
	measurementsValue
	metadataValue
)

type member struct {
	name    string
	value   valueType
	members []member
}

// attemptMembers are the attempt an assign's keys are bound to, its six
// fields in Prima.WorkerAuth's order.
var attemptMembers = func() []member {
	var ms []member
	for _, f := range workerauth.AttemptFields() {
		v := idValue
		if f.Type == macenvelope.Integer {
			v = integerValue
		}
		ms = append(ms, member{name: f.Name, value: v})
	}
	return ms
}()

// messages are each type's members in wire order, which is the encoding's
// order and the decoder's refusal order.
var messages = map[Type][]member{
	TypeAssign: {{name: "assignment", value: textValue}, {name: "input", value: inputValue},
		{name: "keys", value: objectValue, members: []member{
			{name: "attempt", value: objectValue, members: attemptMembers},
			{name: "call", value: keyValue}, {name: "seal", value: keyValue}}}},
	TypeCancelChild: {{name: "execution_id", value: idValue}},
	TypeVouched: {{name: "execution_id", value: idValue}, {name: "attempt", value: idValue},
		{name: "signature", value: signatureValue}},
	TypeChild: {{name: "execution_id", value: idValue}, {name: "attempt", value: idValue}},
	TypeRecipient: {{name: "execution_id", value: idValue}, {name: "attempt", value: idValue},
		{name: "public_key", value: publicKeyValue}},
	TypeComplete: {{name: "execution_id", value: idValue}, {name: "clean", value: booleanValue}},
	TypeExit:     {{name: "runner", value: idValue}, {name: "open", value: idsValue}},
	TypeEvent: {{name: "name", value: nameValue}, {name: "measurements", value: measurementsValue},
		{name: "metadata", value: metadataValue}},
}

const (
	// maxLineValues is the most values a control line has, an exit's MaxOpen ids among
	// them, and maxFrameValues a relay's frame, a head of MaxHeaders among them.
	maxLineValues  = 2 * MaxOpen
	maxFrameValues = 4 * MaxHeaders
)

// wire reads data as one object of at most so many values: a line or a frame of more is
// none that either side writes, whatever it holds.
func wire(data []byte, values int) (map[string]any, bool) {
	v, err := wirejson.ReadWithin(data, values)
	object, ok := v.(map[string]any)
	return object, ok && err == nil
}

// Decode is the message one line carries, with or without the newline
// that ends it, or the first reason it is not a frame
// (Prima.RunnerControl.decode/1): oversize_line, malformed, bad_version,
// unknown_type; for an event, oversize_line past MaxEventLineBytes; then
// each object's unknown member first, by name, and its members in order,
// missing_field, wrong_type, invalid_field or oversize, named by path.
func Decode(line []byte) (Message, error) {
	if n := len(line); n > 0 && line[n-1] == '\n' {
		line = line[:n-1]
	}
	if len(line) > MaxLineBytes {
		return nil, refuse(OversizeLine, "")
	}
	object, ok := wire(line, maxLineValues)
	if !ok {
		return nil, refuse(Malformed, "")
	}
	if !isVersion(object["v"], ControlVersion) {
		return nil, refuse(BadVersion, "")
	}
	name, _ := object["type"].(string)
	t := Type(name)
	members, known := messages[t]
	if !known {
		return nil, refuse(UnknownType, "")
	}
	if t == TypeEvent && len(line) > MaxEventLineBytes {
		return nil, refuse(OversizeLine, "")
	}
	delete(object, "v")
	delete(object, "type")
	read, err := readObject(members, object, "")
	if err != nil {
		return nil, err
	}
	return message(t, read), nil
}

func readObject(members []member, object map[string]any, path string) (map[string]any, error) {
	if name, found := unknown(object, func(name string) bool { return declared(members, name) }); found {
		return nil, refuse(UnknownField, path+name)
	}
	read := make(map[string]any, len(members))
	for _, m := range members {
		name := path + m.name
		v, given := object[m.name]
		if !given {
			return nil, refuse(MissingField, name)
		}
		value, err := readValue(m, name, v, read)
		if err != nil {
			return nil, err
		}
		read[m.name] = value
	}
	return read, nil
}

func declared(members []member, name string) bool {
	for _, m := range members {
		if m.name == name {
			return true
		}
	}
	return false
}

// readValue reads one member, by the members of its object read before
// it, an event's name among them.
func readValue(m member, name string, v any, read map[string]any) (any, error) {
	switch m.value {
	case booleanValue:
		b, ok := v.(bool)
		if !ok {
			return nil, refuse(WrongType, name)
		}
		return b, nil
	case integerValue:
		return readInteger(v, name, 0, wirejson.MaxSafeInteger)
	case idsValue:
		return readIDs(v, name)
	case objectValue, measurementsValue, metadataValue:
		o, ok := v.(map[string]any)
		if !ok {
			return nil, refuse(WrongType, name)
		}
		switch m.value {
		case measurementsValue:
			return readEntry(entries[read["name"].(string)].Measurements, o, name+".")
		case metadataValue:
			return readEntry(entries[read["name"].(string)].Metadata, o, name+".")
		}
		return readObject(m.members, o, name+".")
	}
	s, ok := v.(string)
	if !ok {
		return nil, refuse(WrongType, name)
	}
	switch m.value {
	case textValue:
		if !printable(s, 0x21, 0x7e) {
			return nil, refuse(InvalidField, name)
		}
	case idValue:
		if !macenvelope.Text(s) {
			return nil, refuse(InvalidField, name)
		}
	case publicKeyValue:
		if !recipient.PublicKey(s) {
			return nil, refuse(InvalidField, name)
		}
	case signatureValue:
		if !recipient.Signature(s) {
			return nil, refuse(InvalidField, name)
		}
	case nameValue:
		if _, on := entries[s]; !on {
			return nil, refuse(InvalidField, name)
		}
	case keyValue:
		if len(s) != 64 || !lowerHex(s) {
			return nil, refuse(InvalidField, name)
		}
		b, _ := hex.DecodeString(s)
		defer clear(b)
		k, _ := macenvelope.KeyFromBytes(b)
		return k, nil
	case inputValue:
		// Base64 grows bytes by a third, so a text longer than the largest
		// input's is refused before it is decoded.
		if len(s) > (MaxInputBytes+2)/3*4 {
			return nil, refuse(Oversize, name)
		}
		b, ok := macenvelope.DecodeStd(s)
		if !ok {
			return nil, refuse(InvalidField, name)
		}
		if len(b) > MaxInputBytes {
			return nil, refuse(Oversize, name)
		}
		return b, nil
	}
	return s, nil
}

func lowerHex(s string) bool {
	for i := 0; i < len(s); i++ {
		if (s[i] < '0' || s[i] > '9') && (s[i] < 'a' || s[i] > 'f') {
			return false
		}
	}
	return true
}

// readInteger is v as an integer from lo to hi: wrong_type for no
// integer, a fraction or an exponent among them, and invalid_field for
// one outside the range, of any size.
func readInteger(v any, name string, lo, hi uint64) (uint64, error) {
	if !wirejson.IsInteger(v) {
		return 0, refuse(WrongType, name)
	}
	n, ok := wirejson.Uint(v, hi)
	if !ok || n < lo {
		return 0, refuse(InvalidField, name)
	}
	return n, nil
}

func readIDs(v any, name string) ([]string, error) {
	list, ok := v.([]any)
	if !ok {
		return nil, refuse(WrongType, name)
	}
	if len(list) > MaxOpen {
		return nil, refuse(Oversize, name)
	}
	ids := make([]string, 0, len(list))
	for _, item := range list {
		id, ok := item.(string)
		if !ok || !macenvelope.Text(id) {
			return nil, refuse(InvalidField, name)
		}
		ids = append(ids, id)
	}
	return ids, nil
}

// readEntry reads an event's measurements or metadata by its roster
// members, as readObject reads an object by its members.
func readEntry(members []EventMember, object map[string]any, path string) (map[string]any, error) {
	if name, found := unknown(object, func(name string) bool { return onEntry(members, name) }); found {
		return nil, refuse(UnknownField, path+name)
	}
	read := make(map[string]any, len(members))
	for _, m := range members {
		name := path + m.Name
		v, given := object[m.Name]
		if !given {
			return nil, refuse(MissingField, name)
		}
		value, err := readMember(m.Type, name, v)
		if err != nil {
			return nil, err
		}
		read[m.Name] = value
	}
	return read, nil
}

func onEntry(members []EventMember, name string) bool {
	for _, m := range members {
		if m.Name == name {
			return true
		}
	}
	return false
}

func readMember(t MemberType, name string, v any) (any, error) {
	switch t.Kind {
	case MemberInteger:
		return readInteger(v, name, 0, wirejson.MaxSafeInteger)
	case MemberString:
		s, ok := v.(string)
		switch {
		case !ok:
			return nil, refuse(WrongType, name)
		case len(s) > MaxEventStringBytes:
			return nil, refuse(Oversize, name)
		}
		return s, nil
	case MemberOneOf:
		if t.HTTPStatus && wirejson.IsInteger(v) {
			return readInteger(v, name, 100, 599)
		}
		s, ok := v.(string)
		if !ok {
			return nil, refuse(WrongType, name)
		}
		if !word(t.Words, s) {
			return nil, refuse(InvalidField, name)
		}
		return s, nil
	}
	return nil, refuse(WrongType, name)
}

func word(words []string, s string) bool {
	for _, w := range words {
		if w == s {
			return true
		}
	}
	return false
}

// message is the message of type t whose members readObject read.
func message(t Type, read map[string]any) Message {
	switch t {
	case TypeAssign:
		keys := read["keys"].(map[string]any)
		return Assign{
			Assignment: read["assignment"].(string),
			Input:      read["input"].([]byte),
			Keys: workerauth.AttemptKeys{
				Attempt: macenvelope.Message(keys["attempt"].(map[string]any)),
				Call:    keys["call"].(macenvelope.Key),
				Seal:    keys["seal"].(macenvelope.Key),
			},
		}
	case TypeCancelChild:
		return CancelChild{ExecutionID: read["execution_id"].(string)}
	case TypeVouched:
		return Vouched{ExecutionID: read["execution_id"].(string), Attempt: read["attempt"].(string), Signature: read["signature"].(string)}
	case TypeChild:
		return Child{ExecutionID: read["execution_id"].(string), Attempt: read["attempt"].(string)}
	case TypeRecipient:
		return Recipient{ExecutionID: read["execution_id"].(string), Attempt: read["attempt"].(string), PublicKey: read["public_key"].(string)}
	case TypeComplete:
		return Complete{ExecutionID: read["execution_id"].(string), Clean: read["clean"].(bool)}
	case TypeExit:
		return Exit{Runner: read["runner"].(string), Open: read["open"].([]string)}
	}
	measurements := map[string]uint64{}
	for name, n := range read["measurements"].(map[string]any) {
		measurements[name] = n.(uint64)
	}
	return Event{Name: read["name"].(string), Measurements: measurements, Metadata: read["metadata"].(map[string]any)}
}

// Encode is m's line, ending in its newline (Prima.RunnerControl.encode/1):
// v, type, then m's members in wire order, so a message always encodes
// to the same line. An event's metadata strings longer than
// MaxEventStringBytes are cut first to that many bytes, backed off to a
// character boundary. A message Decode would refuse is refused as Decode
// would name it: a member outside its type or bound is invalid_field, an
// event member its entry lacks unknown_field and one it misses
// missing_field, a message of no type unknown_type, and an event whose
// line is still past MaxEventLineBytes once cut, for strings full of
// characters JSON escapes, oversize_line, so its sender drops it. An
// assign's keys go on the line as their bytes in lowercase hex; a zero
// Key is invalid_field.
func Encode(m Message) ([]byte, error) {
	t, values := fields(m)
	if t == "" {
		return nil, refuse(UnknownType, "")
	}
	members, err := writeObject(messages[t], values, "")
	if err != nil {
		return nil, err
	}
	line, err := wirejson.Write(append(wirejson.Ordered{{Name: "v", Value: ControlVersion}, {Name: "type", Value: string(t)}}, members...))
	if err != nil {
		// Every value written was checked as Decode reads it.
		return nil, refuse(Malformed, "")
	}
	if t == TypeEvent && len(line) > MaxEventLineBytes {
		return nil, refuse(OversizeLine, "")
	}
	return append(line, '\n'), nil
}

// fields are m's type and its members by name, or "" for no message.
func fields(m Message) (Type, map[string]any) {
	switch m := m.(type) {
	case Assign:
		return TypeAssign, map[string]any{"assignment": m.Assignment, "input": m.Input, "keys": map[string]any{
			"attempt": map[string]any(m.Keys.Attempt), "call": m.Keys.Call, "seal": m.Keys.Seal}}
	case CancelChild:
		return TypeCancelChild, map[string]any{"execution_id": m.ExecutionID}
	case Vouched:
		return TypeVouched, map[string]any{"execution_id": m.ExecutionID, "attempt": m.Attempt, "signature": m.Signature}
	case Child:
		return TypeChild, map[string]any{"execution_id": m.ExecutionID, "attempt": m.Attempt}
	case Recipient:
		return TypeRecipient, map[string]any{"execution_id": m.ExecutionID, "attempt": m.Attempt, "public_key": m.PublicKey}
	case Complete:
		return TypeComplete, map[string]any{"execution_id": m.ExecutionID, "clean": m.Clean}
	case Exit:
		return TypeExit, map[string]any{"runner": m.Runner, "open": m.Open}
	case Event:
		return TypeEvent, map[string]any{"name": m.Name, "measurements": m.Measurements, "metadata": m.Metadata}
	}
	return "", nil
}

func writeObject(members []member, values map[string]any, path string) (wirejson.Ordered, error) {
	if name, found := unknown(values, func(name string) bool { return declared(members, name) }); found {
		return nil, refuse(UnknownField, path+name)
	}
	out := make(wirejson.Ordered, 0, len(members))
	for _, m := range members {
		name := path + m.name
		v, given := values[m.name]
		if !given {
			return nil, refuse(MissingField, name)
		}
		w, err := writeValue(m, name, v, values)
		if err != nil {
			return nil, err
		}
		out = append(out, wirejson.Member{Name: m.name, Value: w})
	}
	return out, nil
}

// writeValue is one member as its line carries it, checked as readValue
// reads it back, by the members of its object, an event's name among
// them, which is written and so checked before the members its entry
// gives it.
func writeValue(m member, name string, v any, values map[string]any) (any, error) {
	invalid := refuse(InvalidField, name)
	switch m.value {
	case textValue, idValue, nameValue, publicKeyValue, signatureValue:
		s, ok := v.(string)
		switch {
		case !ok,
			m.value == textValue && !printable(s, 0x21, 0x7e),
			m.value == idValue && !macenvelope.Text(s),
			m.value == publicKeyValue && !recipient.PublicKey(s),
			m.value == signatureValue && !recipient.Signature(s):
			return nil, invalid
		case m.value == nameValue:
			if _, on := entries[s]; !on {
				return nil, invalid
			}
		}
		return s, nil
	case keyValue:
		// The control channel is the one wire a key's bytes travel, to the
		// runner the keeper isolates; the zero Key is no key.
		k, ok := v.(macenvelope.Key)
		if !ok || k.Zero() {
			return nil, invalid
		}
		return string(k.AppendHex(make([]byte, 0, 64))), nil
	case integerValue:
		n, ok := integer(v)
		if !ok {
			return nil, invalid
		}
		return n, nil
	case inputValue:
		b, ok := v.([]byte)
		if !ok || len(b) > MaxInputBytes {
			return nil, invalid
		}
		return base64.StdEncoding.EncodeToString(b), nil
	case booleanValue:
		b, ok := v.(bool)
		if !ok {
			return nil, invalid
		}
		return b, nil
	case idsValue:
		ids, ok := v.([]string)
		if !ok || len(ids) > MaxOpen {
			return nil, invalid
		}
		for _, id := range ids {
			if !macenvelope.Text(id) {
				return nil, invalid
			}
		}
		if ids == nil {
			ids = []string{}
		}
		return ids, nil
	case objectValue:
		o, ok := v.(map[string]any)
		if !ok {
			return nil, invalid
		}
		return writeObject(m.members, o, name+".")
	case measurementsValue:
		ms, ok := v.(map[string]uint64)
		if !ok {
			return nil, invalid
		}
		o := make(map[string]any, len(ms))
		for k, n := range ms {
			o[k] = n
		}
		return writeEntry(entries[values["name"].(string)].Measurements, o, name+".")
	case metadataValue:
		o, ok := v.(map[string]any)
		if !ok {
			return nil, invalid
		}
		return writeEntry(entries[values["name"].(string)].Metadata, o, name+".")
	}
	return nil, invalid
}

// integer is v as an integer field takes it: a uint64, int or int64 from
// 0 to 2^53 − 1, as macenvelope writes an integer field.
func integer(v any) (uint64, bool) {
	var n uint64
	switch v := v.(type) {
	case uint64:
		n = v
	case int:
		if v < 0 {
			return 0, false
		}
		n = uint64(v)
	case int64:
		if v < 0 {
			return 0, false
		}
		n = uint64(v)
	default:
		return 0, false
	}
	return n, n <= wirejson.MaxSafeInteger
}

func writeEntry(members []EventMember, values map[string]any, path string) (wirejson.Ordered, error) {
	if name, found := unknown(values, func(name string) bool { return onEntry(members, name) }); found {
		return nil, refuse(UnknownField, path+name)
	}
	out := make(wirejson.Ordered, 0, len(members))
	for _, m := range members {
		name := path + m.Name
		v, given := values[m.Name]
		if !given {
			return nil, refuse(MissingField, name)
		}
		w, ok := writeMember(m.Type, v)
		if !ok {
			return nil, refuse(InvalidField, name)
		}
		out = append(out, wirejson.Member{Name: m.Name, Value: w})
	}
	return out, nil
}

func writeMember(t MemberType, v any) (any, bool) {
	switch t.Kind {
	case MemberInteger:
		return integer(v)
	case MemberString:
		s, ok := v.(string)
		if !ok || !utf8.ValidString(s) {
			return nil, false
		}
		return cut(s), true
	case MemberOneOf:
		if s, ok := v.(string); ok {
			return s, word(t.Words, s)
		}
		n, ok := integer(v)
		return n, ok && t.HTTPStatus && n >= 100 && n <= 599
	}
	return nil, false
}

// cut is s within MaxEventStringBytes: its first that many bytes, then
// back to the last character boundary, so the cut never splits a UTF-8
// sequence of the valid string it was taken from. Cutting bounds the
// bytes a string holds, not the bytes JSON escapes it to.
func cut(s string) string {
	if len(s) <= MaxEventStringBytes {
		return s
	}
	s = s[:MaxEventStringBytes]
	for !utf8.ValidString(s) {
		s = s[:len(s)-1]
	}
	return s
}
