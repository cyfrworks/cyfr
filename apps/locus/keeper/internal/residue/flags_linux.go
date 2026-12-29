// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package residue

import (
	"errors"

	"golang.org/x/sys/unix"
)

// dirFlags open a path component for *at calls: O_PATH needs only search
// permission on the parent, so a uid reaches its entries under a home root
// it may not list.
const dirFlags = unix.O_PATH | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC

// errNoMount is a kernel that does not say which mount a file is on (before
// Linux 5.8).
var errNoMount = errors.New("this kernel does not say which mount a file is on")

// MountOf is the mount the file name of the directory open as dirfd is on, or
// dirfd itself where name is "": what is mounted at a place is another than what
// the place is in, though both are of one device. A link is not followed. Only
// two answers of one kernel compare, and an id never given twice where the
// kernel has those (Linux 6.8).
func MountOf(dirfd int, name string) (uint64, error) {
	flags := unix.AT_SYMLINK_NOFOLLOW | unix.AT_NO_AUTOMOUNT
	if name == "" {
		flags |= unix.AT_EMPTY_PATH
	}
	for _, mask := range []int{unix.STATX_MNT_ID_UNIQUE, unix.STATX_MNT_ID} {
		var x unix.Statx_t
		if err := unix.Statx(dirfd, name, flags, mask, &x); err != nil {
			return 0, err
		}
		if x.Mask&uint32(mask) != 0 {
			return x.Mnt_id, nil
		}
	}
	return 0, errNoMount
}
