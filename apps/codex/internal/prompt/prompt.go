// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package prompt is whether a person can be asked at the terminal, and how a
// question they interrupt ends.
package prompt

import (
	"errors"
	"os"

	"golang.org/x/term"
)

// ErrAborted is the sentinel commands return when the user aborts a prompt
// (Ctrl+C). main maps it to exit code 130 without printing an error, and it
// unwinds through defers and cleanup hooks.
var ErrAborted = errors.New("aborted")

// IsInteractive returns true if stdin and stdout are terminals and
// interactive mode has not been disabled via flag or environment variable.
func IsInteractive(noInteractiveFlag bool) bool {
	if noInteractiveFlag {
		return false
	}
	if os.Getenv("CYFR_NO_INTERACTIVE") != "" {
		return false
	}
	return term.IsTerminal(int(os.Stdin.Fd())) && term.IsTerminal(int(os.Stdout.Fd()))
}
