// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package refusal holds a CYFR's classified refusal as the command line
// reads it, from every way a CYFR tells one: the device channel's refused
// message (Prima.Device's refused), a tool's error on /mcp, whose class
// rides its _meta, and a JSON-RPC error on /mcp, whose class rides its
// data.
package refusal

// Error is a CYFR's refusal: its class (Prima.Refusal's, "" when the CYFR
// sent none) and the sentence a person reads. Its JSON is the object the
// command line prints for a refusal under --json, {"class", "message"},
// on standard error in place of the Error: line. Err, when set, is the
// error the refusal arrived as (a JSON-RPC error), which errors.Is and
// errors.As reach and whose words the refusal says.
type Error struct {
	Class   string `json:"class"`
	Message string `json:"message"`
	Err     error  `json:"-"`
}

func (e *Error) Error() string {
	if e.Err != nil {
		return e.Err.Error()
	}
	return e.Message
}

func (e *Error) Unwrap() error { return e.Err }

// Pause is whether the refusal may pass on its own: the CYFR could not
// answer now, or is refusing attempts for a moment.
func (e *Error) Pause() bool { return e.Class == "unavailable" || e.Class == "rate_limited" }
