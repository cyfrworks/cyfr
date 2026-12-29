// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !linux

package residue

import (
	"errors"

	"golang.org/x/sys/unix"
)

// dirFlags open a path component for *at calls. Without O_PATH each
// component must be readable; cyfr-locus itself runs on Linux only.
const dirFlags = unix.O_RDONLY | unix.O_DIRECTORY | unix.O_NOFOLLOW | unix.O_CLOEXEC

var errNoMount = errors.New("this system does not say which mount a file is on")

// MountOf is left to the device where the system does not say.
func MountOf(int, string) (uint64, error) { return 0, errNoMount }
