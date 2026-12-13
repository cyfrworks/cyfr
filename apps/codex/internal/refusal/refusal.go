// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package refusal holds a CYFR's classified refusal as the command line
// reads it, from either way a CYFR tells one: the device channel's refused
// message (Prima.Device's refused) and a tool's error on /mcp, whose class
// rides its _meta.
package refusal

// Error is a CYFR's refusal: its class (Prima.Refusal's, "" when the CYFR
// sent none) and the sentence a person reads.
type Error struct{ Class, Message string }

func (e *Error) Error() string { return e.Message }

// Pause is whether the refusal may pass on its own: the CYFR could not
// answer now, or is refusing attempts for a moment.
func (e *Error) Pause() bool { return e.Class == "unavailable" || e.Class == "rate_limited" }
