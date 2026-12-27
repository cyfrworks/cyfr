// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"bytes"
	"context"
	"io"
	"os"
	"testing"

	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

// runCommand runs the command line with args, as given, under ctx.
func runCommand(t *testing.T, ctx context.Context, args ...string) (string, error) {
	t.Helper()
	// Cobra keeps a flag's value from one execution to the next; each run
	// here is a process of its own.
	reset := func() {
		resetFlags()
		rootCmd.SetArgs(nil)
	}
	reset()
	t.Cleanup(reset)
	var forget func(c *cobra.Command)
	forget = func(c *cobra.Command) {
		c.SetContext(nil)
		for _, sub := range c.Commands() {
			sub.Flags().VisitAll(func(f *pflag.Flag) { f.Changed = false })
			forget(sub)
		}
	}
	forget(rootCmd)
	rootCmd.SetArgs(args)
	var err error
	out := captureStdout(t, func() { err = Execute(ctx) })
	return out, err
}

// captureStdout redirects os.Stdout+os.Stderr for the duration of fn and
// returns their combined output. Simplest way to snapshot renderWhoami
// since it writes to fmt.Println (stdout) and fmt.Fprintln(os.Stderr, ...).
func captureStdout(t *testing.T, fn func()) string {
	t.Helper()

	origStdout := os.Stdout
	origStderr := os.Stderr

	rOut, wOut, _ := os.Pipe()
	rErr, wErr, _ := os.Pipe()

	os.Stdout = wOut
	os.Stderr = wErr

	fn()

	wOut.Close()
	wErr.Close()
	os.Stdout = origStdout
	os.Stderr = origStderr

	var outBuf, errBuf bytes.Buffer
	_, _ = io.Copy(&outBuf, rOut)
	_, _ = io.Copy(&errBuf, rErr)

	return outBuf.String() + errBuf.String()
}
