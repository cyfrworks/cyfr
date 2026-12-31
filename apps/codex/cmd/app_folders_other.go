// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows

package cmd

import (
	"os"
	"path/filepath"
	"runtime"
)

// localData is the folder of the data that is this account's on this computer
// alone, as the app itself finds it: on a Mac its application support, and
// elsewhere XDG_DATA_HOME where that is a whole path.
func localData() (string, error) {
	if runtime.GOOS == "darwin" {
		return os.UserConfigDir()
	}
	if data := os.Getenv("XDG_DATA_HOME"); filepath.IsAbs(data) {
		return data, nil
	}
	home, err := os.UserHomeDir()
	return filepath.Join(home, ".local", "share"), err
}
