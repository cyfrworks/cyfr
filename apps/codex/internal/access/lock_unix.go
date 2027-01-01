// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package access

import (
	"errors"
	"os"
	"syscall"
	"time"
)

// lockExclusive takes flock(LOCK_EX|LOCK_NB) on f, reporting busy while
// another open file description holds it. The lock lives on the open
// file description, so every process that inherited the descriptor keeps
// it until the last one closes it.
func lockExclusive(f *os.File) (busy bool, err error) {
	for {
		err = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if !errors.Is(err, syscall.EINTR) {
			break
		}
	}
	if errors.Is(err, syscall.EWOULDBLOCK) {
		return true, nil
	}
	return false, err
}

// unlockExclusive is nothing on Unix: closing the descriptor releases
// this process's share of the lock at once, and an explicit LOCK_UN would
// release the open file description's lock under a docker watchdog that
// inherited the descriptor and must keep it until it exits.
func unlockExclusive(*os.File) {}

// ReplaceFile renames from over to. A rename made durable on every
// platform is ReplaceFile, then SyncDir of its directory.
func ReplaceFile(from, to string) error { return os.Rename(from, to) }

// ReplaceFileWithin is ReplaceFile: who reads a file here is in nobody's way.
func ReplaceFileWithin(from, to string, _ time.Duration) error { return ReplaceFile(from, to) }

// PlaceFile gives from the name to, where nothing is at it, and is
// fs.ErrExist where something is.
func PlaceFile(from, to string) error {
	if err := os.Link(from, to); err != nil {
		return err
	}
	// It has its name by now, whatever becomes of the other.
	os.Remove(from)
	return nil
}

// SyncDir makes a rename or a removal in dir durable.
func SyncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	return errors.Join(d.Sync(), d.Close())
}
