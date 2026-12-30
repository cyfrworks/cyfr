// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !windows

package cmd

import "os"

// mkdirPrivate makes the folder dir, which no other account may enter from
// its first instant on. A dir that is there already is fs.ErrExist.
func mkdirPrivate(dir string) error { return os.Mkdir(dir, 0700) }
