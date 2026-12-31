// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"os"

	"golang.org/x/sys/windows"
)

// projectLocks is Windows' folder of what programs keep for every account.
func projectLocks() string {
	if shared, err := windows.KnownFolderPath(windows.FOLDERID_ProgramData, windows.KF_FLAG_DEFAULT); err == nil {
		return shared
	}
	return os.TempDir()
}

// openShared opens the file at path to lock it, made where there is none.
func openShared(path string) (*os.File, error) {
	f, err := os.Open(path)
	if os.IsNotExist(err) {
		f, err = os.OpenFile(path, os.O_RDONLY|os.O_CREATE, 0o644)
	}
	return f, err
}
