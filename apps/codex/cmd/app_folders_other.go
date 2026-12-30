// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows

package cmd

import (
	"errors"
	"os"
)

// programsFolder is Windows' folder of the programs installed for this account
// alone, which no other system has.
func programsFolder() (string, error) {
	return "", errors.New("only Windows has a folder of an account's own programs")
}

// configFolder is where this account's programs keep their settings.
func configFolder() (string, error) { return os.UserConfigDir() }
