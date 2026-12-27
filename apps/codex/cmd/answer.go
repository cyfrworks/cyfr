// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !cyfr_v2

package cmd

import (
	"fmt"
	"os"

	"github.com/cyfr/codex/internal/ops"
	"github.com/cyfr/codex/internal/output"
)

// answered reads the answer of a completed act, operation as tool.action,
// into answer, a generated answer type, and says whether it could. The act
// is done whatever its answer looks like: one this command line cannot read
// is printed once as given, under --json too, with one line on stderr
// saying so, and the command still exits 0. A refusal its owner declares
// inside the answer is read from the typed answer by the caller.
func answered(operation string, result map[string]any, answer any) bool {
	if err := ops.ReadAnswer(result, answer); err != nil {
		shownAsGiven(operation, result)
		return false
	}
	return true
}

// shownAsGiven prints a completed act's answer once as given, under --json
// too, with one line on stderr saying this command line does not read it.
func shownAsGiven(operation string, result map[string]any) {
	fmt.Fprintf(os.Stderr, "cyfr: CYFR's answer to %s is not the shape this command line reads; shown as given.\n", operation)
	// The key/value layout shows nothing of an empty object or null.
	if len(result) == 0 {
		output.JSON(result)
	} else {
		_ = renderResult(result)
	}
}
