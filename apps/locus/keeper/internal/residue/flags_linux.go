// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package residue

import "golang.org/x/sys/unix"

// dirFlags open a path component for *at calls: O_PATH needs only search
// permission on the parent, so a uid reaches its entries under a home root
// it may not list.
const dirFlags = unix.O_PATH | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC

// mountRoot reports whether the entry name of the directory open as dirfd is
// where something is mounted, of the same device too. A kernel that does not say
// (before Linux 5.8) leaves that to the device.
func mountRoot(dirfd int, name string) bool {
	var x unix.Statx_t
	err := unix.Statx(dirfd, name, unix.AT_SYMLINK_NOFOLLOW|unix.AT_NO_AUTOMOUNT, 0, &x)
	return err == nil && x.Attributes_mask&x.Attributes&unix.STATX_ATTR_MOUNT_ROOT != 0
}
