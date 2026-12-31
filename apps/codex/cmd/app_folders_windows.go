// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build windows

package cmd

import "golang.org/x/sys/windows"

// localData is the folder of the data, and of the programs, that are this
// account's on this computer alone, as Windows itself answers it: the app and
// its installer asked it too, and LOCALAPPDATA changes nothing of it. Windows
// is not asked whether it is there.
func localData() (string, error) {
	return windows.KnownFolderPath(windows.FOLDERID_LocalAppData, windows.KF_FLAG_DONT_VERIFY)
}

// localCache is the same folder: Windows has no other for it.
func localCache() (string, error) { return localData() }
