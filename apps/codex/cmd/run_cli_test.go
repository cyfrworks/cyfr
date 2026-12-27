// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"context"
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
		flagJSON, flagURL, flagContext, flagNoInteractive, flagToken = false, "", "", false, ""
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

// A run's result is printed as the key/value renderer prints it: one
// string holding a line break never reads as two results.
func TestRunResult_OneMultilineStringIsNotTwoResults(t *testing.T) {
	printResult := func(raw string) string {
		t.Helper()
		forgetRunFlags(t)
		srv := newCLIServer(t, "", `{"execution_id":"exec_1","status":"completed","result":`+raw+`}`)
		out, err := runCLI(t, srv, "run", "r:local.x:1.0.0", "api#run")
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	if printResult(`["shopping:\n  - oats"]`) == printResult(`["shopping:", "oats"]`) {
		t.Error("one multiline result prints as two results")
	}
}
