// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package keeperclient

import (
	"context"
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/cyfr/locus/keeper/internal/frame"
	"github.com/cyfr/locus/keeper/internal/protocol"
)

const panicEntryEnv = "KEEPERCLIENT_TEST_PANIC_ENTRY"

// panicking calls each method of a Client, a Place and a Spawn on none, so
// that it panics inside the method.
var panicking = map[string]func(){
	"Client.Lost":  func() { (*Client)(nil).Lost() },
	"Client.Cause": func() { _ = (*Client)(nil).Cause() },
	"Client.Close": func() { (*Client)(nil).Close() },
	"Client.Place": func() {
		_, _ = (*Client)(nil).Place(context.Background(), protocol.Request{ID: "runner_1", Kind: protocol.KindWarm})
	},
	"Client.Drop": func() { (*Client)(nil).Drop("place") },
	"Client.Ask": func() {
		_, _ = (*Client)(nil).Ask(context.Background(), protocol.Request{Type: protocol.TypeAssign, Place: "runner_1", Kind: protocol.KindWarm})
	},
	"Client.Spawn":     func() { _, _ = (*Client)(nil).Spawn(protocol.Request{}) },
	"Place.GiveWay":    func() { (*Place)(nil).GiveWay() },
	"Spawn.SpawnID":    func() { _ = (*Spawn)(nil).SpawnID() },
	"Spawn.Next":       func() { _, _ = (*Spawn)(nil).Next(context.Background()) },
	"Spawn.Taken":      func() { (*Spawn)(nil).Taken() },
	"Spawn.Write":      func() { _ = (*Spawn)(nil).Write(context.Background(), frame.StreamControl, []byte("x")) },
	"Spawn.CloseRelay": func() { (*Spawn)(nil).CloseRelay() },
	"Spawn.Release":    func() { (*Spawn)(nil).Release(0) },
	"Spawn.Signal":     func() { _ = (*Spawn)(nil).Signal("TERM") },
	"Spawn.Resize":     func() { _ = (*Spawn)(nil).Resize(24, 80) },
}

// A panic inside any method of the client ends the process, though its
// caller recovers: each is made to panic in a child process of this test,
// which recovers it and would say it lived on.
func TestAPanicInsideTheClientEndsTheProcessWhateverItsCallerRecovers(t *testing.T) {
	if entry := os.Getenv(panicEntryEnv); entry != "" {
		func() {
			defer func() { _ = recover() }()
			panicking[entry]()
		}()
		os.Stdout.WriteString("the process lived on\n")
		os.Exit(0)
	}
	for entry := range panicking {
		cmd := exec.Command(os.Args[0], "-test.run=^TestAPanicInsideTheClientEndsTheProcessWhateverItsCallerRecovers$")
		cmd.Env = append(os.Environ(), panicEntryEnv+"="+entry)
		out, err := cmd.CombinedOutput()
		if err == nil || strings.Contains(string(out), "the process lived on") ||
			!strings.Contains(string(out), "keeperclient: "+entry+" panicked (runtime error: invalid memory address") {
			t.Errorf("%s's panic, recovered by its caller: %v\n%s", entry, err, out)
		}
	}
}
