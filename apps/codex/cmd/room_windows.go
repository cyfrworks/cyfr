// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"fmt"
	"io/fs"
	"os"

	"golang.org/x/sys/windows"
)

// freeBytes is what this account may still write on the volume that
// holds dir.
func freeBytes(dir string) (uint64, error) {
	name, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return 0, err
	}
	var free uint64
	if err := windows.GetDiskFreeSpaceEx(name, &free, nil, nil); err != nil {
		return 0, err
	}
	return free, nil
}

// openToolLog opens the kept lines file name for adding: made new, this
// account's alone (createPrivate), or,
// where a failed run of this command made it already, that file again only
// where it is a regular file and no link.
func openToolLog(name string) (*os.File, error) {
	f, err := createPrivate(name)
	if !errors.Is(err, fs.ErrExist) {
		return f, err
	}
	if info, err := os.Lstat(name); err != nil || !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%s is there and is not a file", name)
	}
	return os.OpenFile(name, os.O_WRONLY|os.O_APPEND, 0)
}
