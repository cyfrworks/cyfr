// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"fmt"

	"golang.org/x/sys/unix"
)

// directoryOf is the directory dir itself, whatever path it is at: a rename keeps
// it, and a copy, on this disk or another, has one of its own. It is the
// filesystem, the directory's number there and when it was made, since a number is
// given again. "" where the filesystem does not say all three.
func directoryOf(dir string) string {
	var st unix.Statx_t
	var fs unix.Statfs_t
	const asked = unix.STATX_INO | unix.STATX_BTIME
	if unix.Statx(unix.AT_FDCWD, dir, 0, asked, &st) != nil || st.Mask&asked != asked || unix.Statfs(dir, &fs) != nil {
		return ""
	}
	return fmt.Sprintf("%x-%x-%x-%d.%09d", fs.Fsid.Val[0], fs.Fsid.Val[1], st.Ino, st.Btime.Sec, st.Btime.Nsec)
}
