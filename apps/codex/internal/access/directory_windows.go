// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package access

import (
	"fmt"

	"golang.org/x/sys/windows"
)

// directoryOf is the directory dir itself, whatever path it is at: a rename keeps
// it, and a copy, on this disk or another, has one of its own. It is the volume,
// the directory's number there and when it was made. "" where Windows does not say.
func directoryOf(dir string) string {
	name, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return ""
	}
	h, err := windows.CreateFile(name, 0, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, nil, windows.OPEN_EXISTING, windows.FILE_FLAG_BACKUP_SEMANTICS, 0)
	if err != nil {
		return ""
	}
	defer windows.CloseHandle(h)
	var info windows.ByHandleFileInformation
	if windows.GetFileInformationByHandle(h, &info) != nil || info.FileIndexHigh == 0 && info.FileIndexLow == 0 || info.CreationTime == (windows.Filetime{}) {
		return ""
	}
	return fmt.Sprintf("%x-%x%08x-%d", info.VolumeSerialNumber, info.FileIndexHigh, info.FileIndexLow, info.CreationTime.Nanoseconds())
}
