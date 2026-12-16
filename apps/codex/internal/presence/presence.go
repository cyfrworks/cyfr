// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package presence asks the person at this computer to show they are there,
// by the system's own prompt: Touch ID or the login password on macOS,
// Windows Hello on Windows. The CYFR app asks it before a key the system's
// key store opens confirms a change, where a device keeping its key under a
// PIN or a passphrase asks for that. It proves a person to this process
// alone: nothing it answers is signed or sent anywhere.
//
// Both systems are called without cgo, since cyfr is built without it. Any
// other system has no such prompt (Available is false), and neither has a
// Windows with no Windows Hello set up.
package presence

import (
	"context"
	"errors"
)

var (
	// ErrNotProved is a prompt the person cancelled, failed or let run out.
	ErrNotProved = errors.New("the person did not confirm")
	// ErrUnavailable is a system that could not ask.
	ErrUnavailable = errors.New("this computer could not ask")
)

// Available is whether this computer can ask the person at it now, without
// asking them anything.
func Available() bool { return available() }

// Prove asks the person at this computer to show they are there, and is nil
// once they did. reason follows "CYFR is trying to" in the prompt's words.
// The prompt goes with ctx.
func Prove(ctx context.Context, reason string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	return prove(ctx, reason)
}
