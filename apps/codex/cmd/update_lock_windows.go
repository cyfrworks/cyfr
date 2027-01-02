// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build windows

package cmd

import (
	"os"
	"path/filepath"
)

// updateLockPath is the lock one cyfr update at a time holds for this
// account, whose CYFR app the MSI installs for it alone, in its own
// temporary folder. A variable so tests stand in for it.
var updateLockPath = filepath.Join(os.TempDir(), "cyfr-update.lock")
