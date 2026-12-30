// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build windows

package cmd

import "golang.org/x/sys/windows"

// programsFolder and configFolder are the folders this account's programs and
// their settings are installed in, as Windows itself answers them: the app's
// installer asked it too, and LOCALAPPDATA and APPDATA change nothing of
// either. Windows is not asked whether they are there.
func programsFolder() (string, error) { return knownFolder(windows.FOLDERID_LocalAppData) }

func configFolder() (string, error) { return knownFolder(windows.FOLDERID_RoamingAppData) }

func knownFolder(id *windows.KNOWNFOLDERID) (string, error) {
	return windows.KnownFolderPath(id, windows.KF_FLAG_DONT_VERIFY)
}
