// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"fmt"
	"syscall"
)

// directoryOf is the directory dir itself, whatever path it is at: a rename keeps
// it, and a copy, on this disk or another, has one of its own. It is the
// directory's number and when it was made, which a copy may keep, and the number not.
// "" where the filesystem does not say both.
func directoryOf(dir string) string {
	var st syscall.Stat_t
	if syscall.Stat(dir, &st) != nil || st.Ino == 0 || st.Birthtimespec.Sec <= 0 {
		return ""
	}
	return fmt.Sprintf("%x-%d.%09d", st.Ino, st.Birthtimespec.Sec, st.Birthtimespec.Nsec)
}
