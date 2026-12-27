// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import "testing"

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
