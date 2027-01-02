// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package access

import (
	"errors"
	"io/fs"
	"os"
	"syscall"
)

// projectLocks is the temporary folder of the whole computer. TMPDIR names
// each account's own.
func projectLocks() string { return "/tmp" }

// openShared opens the file at path to lock it, made where there is none, for
// any account to read, since a lock needs no more. It follows no link and waits
// for nobody at a pipe, and an existing one is opened without making it: a sticky
// folder may refuse that of another account's file, to root as well.
func openShared(path string) (*os.File, error) {
	for {
		f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
		if !errors.Is(err, fs.ErrNotExist) {
			return f, err
		}
		f, err = os.OpenFile(path, os.O_RDONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o644)
		if errors.Is(err, fs.ErrExist) {
			continue
		}
		if err == nil {
			err = f.Chmod(0o644)
		}
		return f, err
	}
}
