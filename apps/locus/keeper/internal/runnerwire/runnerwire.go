// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package runnerwire is Prima.RunnerControl and Prima.RunnerRelay in Go:
// the two channels between a worker service and each of its runners,
// either side of each. The control channel (Encode, Decode) carries one
// JSON object a line on the runner's file descriptor 3; the relay
// (Channel) carries length-prefixed JSON frames on its descriptor 4,
// numbered in each direction, and keeps one side's view of the calls
// unanswered, the fetches open and each fetch's credit. Prima's modules
// are the one definition, and contracts/vectors/runner_control.json and
// runner_relay.json hold this package to them.
//
// Every refusal is a *Refusal: its reason as the vectors spell it and,
// where it refuses a member, that member's path. It carries no value of
// what it refused, and no message or frame of this package prints an
// assignment, an input, a key, a signed header, a body, an attached
// frame, a fetch's headers, path or URL: they print as their sizes.
package runnerwire

import (
	"strconv"

	"github.com/cyfr/locus/keeper/internal/wire/wirejson"
)

// Side is an end of a channel: the runner's or its worker service's.
type Side string

const (
	Runner  Side = "runner"
	Service Side = "service"
	// Either is the sender of a relay frame both sides send, a close. No
	// channel is opened on it.
	Either Side = "either"
)

// Reason is why a line, a message or a frame is refused, or why a relay
// channel closes, spelled as the vectors spell it.
type Reason string

// The decoders' reasons, in the order each wire's decoder decides them,
// the control channel's first.
const (
	OversizeLine     Reason = "oversize_line"
	Malformed        Reason = "malformed"
	BadVersion       Reason = "bad_version"
	UnknownType      Reason = "unknown_type"
	UnknownField     Reason = "unknown_field"
	MissingField     Reason = "missing_field"
	WrongType        Reason = "wrong_type"
	InvalidField     Reason = "invalid_field"
	Oversize         Reason = "oversize"
	FrameTooLarge    Reason = "frame_too_large"
	UnknownKind      Reason = "unknown_kind"
	WrongDirection   Reason = "wrong_direction"
	BodyTooLarge     Reason = "body_too_large"
	OutOfOrder       Reason = "out_of_order"
	UnknownAttempt   Reason = "unknown_attempt"
	UnknownReference Reason = "unknown_reference"
	WrongAnswer      Reason = "wrong_answer"
	CreditExceeded   Reason = "credit_exceeded"
)

// The reasons a relay channel closes for beside its decoder's: the end of
// its work, and a worker service's own refusals of a runner's frame.
const (
	Done            Reason = "done"
	TakeRate        Reason = "take_rate"
	TooManyCalls    Reason = "too_many_calls"
	TooManyFetches  Reason = "too_many_fetches"
	UnknownPin      Reason = "unknown_pin"
	AttemptMismatch Reason = "attempt_mismatch"
	RunnerMismatch  Reason = "runner_mismatch"
	BootMismatch    Reason = "boot_mismatch"
	MemberMismatch  Reason = "member_mismatch"
	UnknownVersion  Reason = "unknown_version"
	OutsideWindow   Reason = "outside_window"
	BadMAC          Reason = "bad_mac"
	MalformedCall   Reason = "malformed_call"
	RequestTooLarge Reason = "request_too_large"
)

// Refusal is a refusal for Reason. Field is the path of the member it
// refuses (clean, keys.attempt.fence, metadata.status), or "" for one
// that refuses no member; an unknown member's path is its name as the
// peer spelled it.
type Refusal struct {
	Reason Reason
	Field  string
}

func (r *Refusal) Error() string {
	if r.Field == "" {
		return string(r.Reason)
	}
	return string(r.Reason) + " " + strconv.Quote(r.Field)
}

func refuse(reason Reason, field string) error { return &Refusal{Reason: reason, Field: field} }

// names is whether a refusal for reason names a member, which a close
// carries as malformed.
func (r Reason) names() bool {
	switch r {
	case UnknownField, MissingField, WrongType, InvalidField, Oversize:
		return true
	}
	return false
}

// isVersion is whether v is the integer version, as Prima matches a
// frame's v: 1, never 1.0 or "1".
func isVersion(v any, version uint64) bool {
	n, ok := wirejson.Uint(v, wirejson.MaxSafeInteger)
	return ok && n == version
}

// unknown is the first member of object by name that known does not
// take, as Prima's decoders and encoders name one.
func unknown(object map[string]any, known func(string) bool) (string, bool) {
	first, found := "", false
	for name := range object {
		if !known(name) && (!found || name < first) {
			first, found = name, true
		}
	}
	return first, found
}

// printable is whether s is 1 byte or more, each from lo to hi.
func printable(s string, lo, hi byte) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < lo || s[i] > hi {
			return false
		}
	}
	return true
}
