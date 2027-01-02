// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"

	"github.com/cyfr/codex/internal/access"
)

// errUpdateRuns is the refusal of a second cyfr update while one runs.
var errUpdateRuns = errors.New("Another cyfr update is running on this computer. Nothing was changed. Run 'cyfr update' again once it has finished")

// lockUpdate takes the lock one cyfr update at a time holds while it
// replaces this program (updateLockPath), before anything is downloaded, and
// answers what lets it go; a second update is refused (errUpdateRuns). The
// lock is not handed over: the program the update goes on as runs the stack's
// step under the stack's own lock.
func lockUpdate() (func(), error) {
	release, busy, err := access.TakeShared(updateLockPath)
	switch {
	case busy:
		return nil, errUpdateRuns
	case err != nil:
		return nil, fmt.Errorf("cyfr update could not take its lock %s (%v); nothing was changed", updateLockPath, err)
	}
	return release, nil
}
