// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package workerauth is the worker protocol's keys, headers and seals
// (prima::locus::worker and prima::locus::host_api), the worker service's
// side: how the keys of an attempt reach the service and how the attempt's
// host calls are signed and sealed, spelled with package macenvelope.
// contracts/vectors/worker_auth.json holds this package and the home's end to
// one wire.
//
// A worker service is given each home's worker key (locushomes.WorkerKey,
// which the keeper derives) and derives from it the key it holds:
//
//	DispatchSealKey(worker key)   opens the keys of an attempt the home started on the service
//
// For each attempt it started it holds the attempt's call and seal keys,
// opened from what CYFR sealed for it (OpenAttemptKeys). What only CYFR
// does with the root (the assign key, an attempt's keys) is not here; the
// vector tests make it themselves. It verifies a host call its runner hands
// it under the attempt's call key before the call goes to the home
// (VerifyHostCallHeaderUnder), by the header alone, and answers the first
// refusal in this order: ErrUnknownVersion,
// ErrMalformed, ErrOutsideWindow (a timestamp more than WindowMs from the
// clock, either side; at WindowMs it verifies), ErrBadMAC. VerifyBody
// then checks the body read afterwards against the hash the header named.
package workerauth

import (
	"encoding/binary"
	"errors"
	"strings"

	"github.com/cyfr/locus/keeper/internal/wire/macenvelope"
	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// WindowMs is how far a header's ts may be from the verifier's clock, in
// milliseconds, on either side.
const WindowMs = 30_000

var (
	ErrUnknownVersion = macenvelope.ErrUnknownVersion
	ErrMalformed      = macenvelope.ErrMalformed
	ErrOutsideWindow  = macenvelope.ErrOutsideWindow
	ErrBadMAC         = macenvelope.ErrBadMAC
	ErrUnsealable     = macenvelope.ErrUnsealable
)

var label = macenvelope.Label("runtime")

// AttemptFields are an attempt's six fields, in their order, a fresh list
// each call.
func AttemptFields() []macenvelope.Field {
	return append([]macenvelope.Field(nil), attemptFieldList...)
}

var attemptFieldList = []macenvelope.Field{
	{Name: "athanor_id", Type: macenvelope.String},
	{Name: "execution_id", Type: macenvelope.String},
	{Name: "attempt", Type: macenvelope.String},
	{Name: "fence", Type: macenvelope.Integer},
	{Name: "generation", Type: macenvelope.Integer},
	{Name: "service", Type: macenvelope.String},
}

// Call is a host call's envelope: the attempt's fields, the boot and the
// runner presenting it, the member it is addressed to, ts and a nonce.
var Call = macenvelope.Envelope{Prefix: label, Kind: "call", Fields: append(append([]macenvelope.Field{}, attemptFieldList...),
	macenvelope.Field{Name: "boot", Type: macenvelope.String},
	macenvelope.Field{Name: "runner", Type: macenvelope.String},
	macenvelope.Field{Name: "member", Type: macenvelope.String},
	macenvelope.Field{Name: "ts", Type: macenvelope.Integer},
	macenvelope.Field{Name: "nonce", Type: macenvelope.String},
)}

// MaxCallHeaderBytes is the most bytes a host call's header spans with a
// MAC an HMAC-SHA256 can be (43 characters): Prima's
// max_host_call_header_bytes/0, runner_relay.json's
// max_signed_header_bytes.
var MaxCallHeaderBytes = Call.MaxHeaderBytes() - macenvelope.MaxText + 43

// DispatchSealKey seals the attempt keys a worker service is started with.
func DispatchSealKey(worker macenvelope.Key) macenvelope.Key {
	return macenvelope.Derive(worker, label+"/dseal")
}

// AttemptKeys are an attempt and the two keys of it a worker service
// holds; they print as their attempt and two redacted keys.
type AttemptKeys struct {
	Attempt macenvelope.Message
	Call    macenvelope.Key
	Seal    macenvelope.Key
}

const attemptKeysLabel = "cyfr-locus/v1/runtime/attempt-keys"

// OpenAttemptKeys opens what CYFR sealed for this worker service with its
// dispatch seal key: base64url(attempt) "." sealed, attempt being a JSON
// object of exactly the six attempt fields, each of its type, and sealed
// the call key then the seal key, 32 bytes each, sealed to the attempt it
// names. Anything else is ErrUnsealable.
func OpenAttemptKeys(sealKey macenvelope.Key, sealed string) (AttemptKeys, error) {
	named, box, found := strings.Cut(sealed, ".")
	if !found || strings.Contains(box, ".") {
		return AttemptKeys{}, ErrUnsealable
	}
	attempt, ok := readAttempt(named)
	if !ok {
		return AttemptKeys{}, ErrUnsealable
	}
	plain, err := macenvelope.Open(sealKey, attemptKeysLabel, attemptFieldList, attempt, box)
	if err != nil || len(plain) != 64 {
		return AttemptKeys{}, ErrUnsealable
	}
	call, _ := macenvelope.KeyFromBytes(plain[:32])
	seal, _ := macenvelope.KeyFromBytes(plain[32:])
	clear(plain)
	return AttemptKeys{Attempt: attempt, Call: call, Seal: seal}, nil
}

// readAttempt is the attempt sealed keys name: exactly its six fields,
// each of its type. Their values are held to the field rules where the
// seal is opened under them.
func readAttempt(named string) (macenvelope.Message, bool) {
	raw, ok := macenvelope.DecodeURL(named)
	if !ok {
		return nil, false
	}
	// It is read before the seal says whose it is.
	read, err := wirejson.ReadWithin(raw, 4*len(attemptFieldList))
	wire, isObject := read.(map[string]any)
	if err != nil || !isObject || len(wire) != len(attemptFieldList) {
		return nil, false
	}
	attempt := make(macenvelope.Message, len(attemptFieldList))
	for _, f := range attemptFieldList {
		v, given := wire[f.Name]
		if !given {
			return nil, false
		}
		switch f.Type {
		case macenvelope.String:
			s, isString := v.(string)
			if !isString {
				return nil, false
			}
			attempt[f.Name] = s
		case macenvelope.Integer:
			if !wirejson.IsInteger(v) {
				return nil, false
			}
			// An integer the field takes no value of, of any size, is held
			// as one past the field's range, so the seal does not open.
			n, inRange := wirejson.Uint(v, macenvelope.MaxInteger)
			if !inRange {
				n = macenvelope.MaxInteger + 1
			}
			attempt[f.Name] = n
		}
	}
	return attempt, true
}

// Direction is which half of a host call a sealed value is.
type Direction string

// Admits is what admits a child, beside the answer to its admit_child: all of an
// admission that a worker service opens (Admission).
const (
	Body   Direction = "body"
	Answer Direction = "answer"
	Admits Direction = "admits"
)

func (d Direction) label() (string, bool) {
	switch d {
	case Body:
		return "cyfr-locus/v1/runtime/call-body", true
	case Answer:
		return "cyfr-locus/v1/runtime/call-answer", true
	case Admits:
		return "cyfr-locus/v1/runtime/call-admits", true
	}
	return "", false
}

// SealedBytes is the bytes SealCall writes for a plaintext of n bytes.
func SealedBytes(n int) int {
	raw := 28 + n
	tail := [3]int{0, 2, 3}[raw%3]
	return raw/3*4 + tail
}

// SealCall seals one half of a host call with the attempt's seal key,
// bound to the call's header fields, under an iv it draws for this seal
// alone.
func SealCall(sealKey macenvelope.Key, d Direction, call macenvelope.Message, plaintext []byte) (string, error) {
	l, ok := d.label()
	if !ok {
		return "", errors.New("no such direction")
	}
	return macenvelope.Seal(sealKey, l, Call.Fields, call, plaintext)
}

// OpenCall opens what SealCall sealed, as the same direction of the same
// call; anything else is ErrUnsealable.
func OpenCall(sealKey macenvelope.Key, d Direction, call macenvelope.Message, sealed string) ([]byte, error) {
	l, ok := d.label()
	if !ok {
		return nil, ErrUnsealable
	}
	plain, err := macenvelope.Open(sealKey, l, Call.Fields, call, sealed)
	if err != nil {
		return nil, ErrUnsealable
	}
	return plain, nil
}

// AdmissionDot parts an admission's two sealed texts, what admits the child and the
// answer beside it; neither, nor an answer that admits nobody, has one of its own.
const AdmissionDot = '.'

// HostCallHeader is the header for a host call of body, signed with the
// attempt's call key.
func HostCallHeader(callKey macenvelope.Key, call macenvelope.Message, body []byte) (string, error) {
	return Call.Header(callKey, call, body)
}

// Verified is a header's authenticated fields and the body hash it names.
type Verified struct {
	Fields   macenvelope.Message
	BodyHash string
}

// VerifyHostCallHeaderUnder verifies a host call's header under callKey,
// the attempt's call key as its holder has it, at now (Unix ms). The
// generation and the member are CYFR's to check, against its standing.
func VerifyHostCallHeaderUnder(callKey macenvelope.Key, header string, now int64) (Verified, error) {
	p, err := Call.VerifyAt(callKey, header, now, WindowMs)
	if err != nil {
		return Verified{}, err
	}
	return Verified{Fields: p.Message, BodyHash: p.BodyHash}, nil
}

// VerifyBody checks body against the hash a verified header named; another
// body is ErrBadMAC, as the one-step verifiers answer it.
func VerifyBody(bodyHash string, body []byte) error {
	if !macenvelope.VerifyBody(bodyHash, body) {
		return ErrBadMAC
	}
	return nil
}

// An attached request's answer is a stream of frames: a 4-byte big-endian
// length, one kind byte in clear (h head, c chunk, e end, x error) and a
// sealed value. A worker service carries them unopened.
const (
	// MaxFrameBytes is the most a frame spans after its length prefix.
	MaxFrameBytes = 65_536
	// MaxChunkBytes is the most body bytes one chunk carries.
	MaxChunkBytes = 32_768
)

// ErrFrameTooLarge is a frame whose length is past MaxFrameBytes, known as
// soon as its length is in.
var ErrFrameTooLarge = errors.New("frame_too_large")

// FrameHeadBytes are the bytes of a frame's length, which begin it.
const FrameHeadBytes = 4

// FrameBytes is how long the frame that head begins is after it, or
// ErrFrameTooLarge or ErrMalformed for one there is not.
func FrameBytes(head [FrameHeadBytes]byte) (int, error) {
	switch n := binary.BigEndian.Uint32(head[:]); {
	case n > MaxFrameBytes:
		return 0, ErrFrameTooLarge
	case n < 2:
		return 0, ErrMalformed
	default:
		return int(n), nil
	}
}

// FrameBodyBytes is the body bytes a frame of bytes bytes, its kind byte and
// sealed value, carries, read from the sealed value's length without opening
// it: a chunk's plaintext length under the seal's layout (unpadded base64url
// of the 12-byte IV, the 16-byte tag and the ciphertext); every other kind
// carries none, nor does a length no seal produces.
func FrameBodyBytes(kind byte, bytes int) int {
	if kind != 'c' {
		return 0
	}
	n := bytes - 1
	var decoded int
	switch n % 4 {
	case 0:
		decoded = n / 4 * 3
	case 2:
		decoded = n/4*3 + 1
	case 3:
		decoded = n/4*3 + 2
	case 1:
		decoded = 0
	}
	return max(decoded-28, 0)
}
