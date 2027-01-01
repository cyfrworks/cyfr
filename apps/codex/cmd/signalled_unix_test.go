// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

import (
	"os"
	"syscall"
	"testing"
	"time"
)

// A Ctrl-C that is an answer does not end the command, and the next one does; what
// stops the command from outside, or as its terminal closes, is never one.
func TestACtrlCThatIsAnAnswerDoesNotEndTheCommand(t *testing.T) {
	send := func(s syscall.Signal) {
		t.Helper()
		if err := syscall.Kill(os.Getpid(), s); err != nil {
			t.Fatal(err)
		}
	}
	for name, ends := range map[string]syscall.Signal{"another Ctrl-C": syscall.SIGINT, "a stop": syscall.SIGTERM, "the terminal closed": syscall.SIGHUP} {
		t.Run(name, func(t *testing.T) {
			ctx, stop := signalled()
			defer stop()
			pressed := make(chan struct{})
			done := untilCtrlC(func() { close(pressed) })
			defer done()
			if ends == syscall.SIGINT {
				send(syscall.SIGINT)
				select {
				case <-pressed:
				case <-time.After(10 * time.Second):
					t.Fatal("the Ctrl-C was not taken")
				}
				if ctx.Err() != nil {
					t.Fatal("the Ctrl-C that was taken ended the command")
				}
			}
			send(ends)
			select {
			case <-ctx.Done():
			case <-time.After(10 * time.Second):
				t.Fatalf("%v did not end the command", ends)
			}
		})
	}
}
