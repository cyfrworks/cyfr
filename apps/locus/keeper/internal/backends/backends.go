// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package backends is the backends role's service: the programs CYFR
// registers, one owner per athanor and server row, each program's sessions
// a process the keeper runs in the pool backends, their kept homes on
// their person's disk, and that disk's removal. The wire is Prima's
// (package locusbackends holds its text, its codec and its pure
// functions); this package owns what waits and what ends.
//
// What owns what:
//   - the service (service.go) answers every request in the listener's
//     order, holding the keys, the boot, the nonces, the answering count;
//   - the table (table.go, opens.go, homes.go) holds every owner's state
//     under one lock, by the three rules at the top of table.go;
//   - a session (session.go) is one goroutine, from its preparation to its
//     spawn's last event;
//   - the buffers (buffer.go) hold every session's unread output under one
//     lock and the role's one bound;
//   - every keeper ask beside a session's own runs as a job, a goroutine of
//     its own whose answer comes back to the table.
//
// Panics, by where the fault is:
//   - a session's own goroutine recovers its own panic. It handles what a
//     program writes (lines, chunks, masking, the buffer), where an odd
//     input is most likely to find a fault, and one person's program must
//     not end every person's programs on the machine. The service ends that
//     session with no grace, as its own ending and no crash, logs one line
//     naming the fault's class and nothing the program wrote, and reads its
//     spawn on to its release, so its key is free then;
//   - the table and the handlers recover nothing. A fault under the table's
//     lock may leave the owners' state, which is authority, half changed:
//     each table method and the handler defer fatal, which ends the role,
//     and the keeper starts it again with a new boot, which every caller
//     meets (stale_boot, lifetime_over). net/http would recover a handler's
//     panic by itself and fail that request alone, so the end is made here.
package backends

import (
	"crypto/rand"
	"encoding/hex"
	"os"
	"runtime"
	"runtime/debug"

	"github.com/cyfr/locus/keeper/internal/count"
	lb "github.com/cyfr/locus/keeper/internal/wire/locusbackends"
)

// Options are what the service runs on.
type Options struct {
	// Keys are the service's keys (role.Backends); zero Keys refuse every
	// header.
	Keys lb.Keys
	// Boot is the service's lifetime, which every answer names (NewBoot).
	Boot string
	// Keeper runs the sessions.
	Keeper Keeper
	// Clock is the role's time; nil is the machine's.
	Clock Clock
	// Count is the role's answering count; Unread the bound of its unread
	// output (locusroles.Backends).
	Count  *count.Count
	Unread uint64
	// Log is the role's log.
	Log Logger
	// SessionID mints a session's id; nil mints random ones.
	SessionID func() string
}

// NewBoot is a new lifetime of the service: text the core holds opaque.
func NewBoot() string { return "bb_" + randomHex() }

func randomHex() string {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		panic("backends: no randomness: " + err.Error())
	}
	return hex.EncodeToString(raw[:])
}

// randomSessionID is a session's id: ss_ and 32 hexadecimal digits.
func randomSessionID() string { return "ss_" + randomHex() }

// fatal ends the process for a panic raised inside entry, deferred first
// in it: the panic is raised again on a goroutine of its own, where nothing
// recovers it, and the caller waits for the process to end. What it raises
// names the entry and, for a fault of the runtime's, the fault; never the
// panic's own value, which may carry what the table holds.
func fatal(entry string) {
	r := recover()
	if r == nil {
		return
	}
	why := "a panic"
	if fault, ok := r.(runtime.Error); ok {
		why = fault.Error()
	}
	_, _ = os.Stderr.Write(debug.Stack())
	go func() { panic("backends: " + entry + " panicked (" + why + "); the role ends") }()
	select {}
}
