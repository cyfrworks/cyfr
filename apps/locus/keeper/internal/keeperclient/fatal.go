// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"os"
	"runtime"
	"runtime/debug"
)

// fatal ends the process for a panic raised inside entry, a method of a
// Client, a Place or a Spawn, deferred first in each. Its caller may
// recover panics of its own, and a client a panic left part way (a lock
// held, a write queued and never answered, a route never removed) would
// hang its role rather than end it: so the panic is raised again on a
// goroutine of its own, where nothing recovers it, and the caller waits for
// the process to end. The keeper's restart of the role is the only restart.
//
// What it raises names the entry and, for a fault of the runtime's, the
// fault; never the panic's own value, which may carry what the client
// holds. The stack that panicked is written to standard error first.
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
	go func() { panic("keeperclient: " + entry + " panicked (" + why + "); the role ends") }()
	select {}
}
