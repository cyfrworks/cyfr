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
// alone, as the app itself finds it: on a Mac its application support.
func localData() (string, error) {
	if runtime.GOOS == "darwin" {
		return os.UserConfigDir()
	}
	return desktopFolder("XDG_DATA_HOME", ".local", "share")
}

// localCache is the folder of what this account's programs keep there only to
// be faster, as the app itself finds it.
func localCache() (string, error) {
	if runtime.GOOS == "darwin" {
		return os.UserCacheDir()
	}
	return desktopFolder("XDG_CACHE_HOME", ".cache")
}

// desktopFolder is the folder that variable names where that is a whole path,
// and else the usual one in the account's own.
func desktopFolder(variable string, usual ...string) (string, error) {
	if told := os.Getenv(variable); filepath.IsAbs(told) {
		return told, nil
	}
	home, err := os.UserHomeDir()
	return filepath.Join(append([]string{home}, usual...)...), err
}
