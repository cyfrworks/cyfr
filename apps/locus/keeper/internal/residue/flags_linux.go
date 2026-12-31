// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package residue

import (
	"errors"
	"strconv"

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

// openOwn opens the directory name of the directory open as dirfd to be listed
// and emptied, its owner's to do so from then on, once is answers nil of what was
// opened there: that very directory is changed and opened, by no name again.
func openOwn(dirfd int, name string, is func(fd int) error) (int, error) {
	at, err := unix.Openat(dirfd, name, dirFlags, 0)
	if err != nil {
		return -1, err
	}
	defer unix.Close(at)
	if err := is(at); err != nil {
		return -1, err
	}
	// chmod takes no O_PATH descriptor; its name under /proc is the file itself.
	_ = unix.Chmod("/proc/self/fd/"+strconv.Itoa(at), 0o700)
	return unix.Openat(at, ".", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
}
