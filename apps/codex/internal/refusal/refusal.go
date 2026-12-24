// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package refusal holds a CYFR's classified refusal as the command line
// reads it, from every way a CYFR tells one: the device channel's refused
// message (Prima.Device's refused), a tool's error on /mcp, whose class
// rides its _meta, and a JSON-RPC error on /mcp, whose class rides its
// data.
package refusal

import (
	"cmp"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
)

// Error is a CYFR's refusal: its class (Prima.Refusal's, "" when the CYFR
// sent none) and the sentence a person reads. Its JSON is the object the
// command line prints for a refusal under --json, {"class", "message"},
// on standard error in place of the Error: line. Err, when set, is the
// error the refusal arrived as (a JSON-RPC error), which errors.Is and
// errors.As reach and whose words the refusal says. A run that broke is
// refused under its id, ExecutionID, in the JSON too.
type Error struct {
	Class       string `json:"class"`
	Message     string `json:"message"`
	ExecutionID string `json:"execution_id,omitempty"`
	Err         error  `json:"-"`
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

// Status is the HTTP status of an answer that was no answer to what was
// asked, and nothing else of it.
type Status int

func (s Status) Error() string { return fmt.Sprintf("HTTP %d", int(s)) }

// Busy is said of a bound a CYFR answered 429 with, where the answer is no
// refusal this app reads (Of).
const Busy = "This CYFR takes no more connections from this computer for a moment. Try again in a minute."

// Of is the refusal a CYFR answered an HTTP request with, as its error body
// carries it ({"code", "message"}, CyfrWeb.ApiError): its class and the
// sentence a person reads, a bound's with when to try again. A body that
// is no such refusal is fallback's sentence, in class.
func Of(resp *http.Response, class, fallback string) *Error {
	var body struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	}
	if resp != nil && resp.Body != nil {
		raw, err := io.ReadAll(io.LimitReader(resp.Body, 4<<10))
		if err == nil && json.Unmarshal(raw, &body) == nil && body.Message != "" {
			return &Error{Class: cmp.Or(body.Code, class), Message: body.Message}
		}
	}
	return &Error{Class: class, Message: fallback}
}
