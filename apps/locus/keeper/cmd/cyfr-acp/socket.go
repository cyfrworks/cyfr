// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

import (
	"encoding/json"

	"github.com/cyfr/locus/keeper/internal/brainwire"
	"github.com/cyfr/locus/keeper/internal/toolsock"
)

// The driver's side of its tool socket (toolsock.Handler): the program's
// calls of CYFR's tools, which reach it through CYFR's stub.

// Tools are the start's, which the stub lists.
func (d *driver) Tools() []brainwire.Tool { return d.tools }

// Listed qualifies a start that waits for its tools to reach the program.
func (d *driver) Listed() error {
	d.listed = true
	if st := d.starting; st != nil && st.stage == stageTools {
		// The session is looked at once more: its options may have changed.
		return d.configure(st)
	}
	return nil
}

// Called shows a call as an ask of the native turn under way.
func (d *driver) Called(ask, name string, arguments json.RawMessage) (string, error) {
	if !d.running() || d.signedOut {
		return "CYFR runs no call before its session has started.", nil
	}
	work := ""
	if d.turn != nil {
		work = d.turn.work
	}
	e, refusal := toolsock.Shown(d.gen, work, ask, name, arguments)
	if refusal != "" {
		return refusal, nil
	}
	if d.turn != nil {
		// What a call of CYFR's does comes after what the turn said before
		// it.
		if err := d.saidBeforeCall(); err != nil {
			return "", err
		}
	}
	return "", d.c.Emit(e)
}

// closeSocket closes the start's tool socket, if one stands.
func (d *driver) closeSocket() {
	if d.sock != nil {
		d.sock.Close()
		d.sock = nil
	}
}
