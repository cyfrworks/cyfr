// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package stage

import (
	"strings"

	"golang.org/x/sys/unix"
)

// NoCoreDump is the core limit, soft and hard, of the keeper and of every
// process it starts. The kernel (fs/coredump.c) writes no core file below
// a page, and pipes nothing to a piped core_pattern's collector, which
// runs as root on the host, at a soft limit of exactly 1: at 0 it would
// pipe the whole memory. A process without CAP_SYS_RESOURCE in the
// initial user namespace cannot raise the hard limit again.
var NoCoreDump = unix.Rlimit{Cur: 1, Max: 1}

// ForbidCoreDumps gives the calling process NoCoreDump, which every
// process it starts afterwards inherits. It fails where the hard limit is
// already below 1 and cannot be raised.
func ForbidCoreDumps() error {
	limit := NoCoreDump
	return unix.Setrlimit(unix.RLIMIT_CORE, &limit)
}

// CorePatternPath is the host's core_pattern, which no namespace has a
// copy of.
const CorePatternPath = "/proc/sys/kernel/core_pattern"

// CorePatternWarning is the keeper's warning for the host's core_pattern,
// or "": a pattern that names a socket (`@` or `@@`) is handed a dying
// process's memory whatever its core limit.
func CorePatternWarning(pattern string) string {
	pattern = strings.TrimSpace(pattern)
	if !strings.HasPrefix(pattern, "@") {
		return ""
	}
	return "the host's kernel.core_pattern " + pattern + " sends a crashing process's memory to a socket, which no core limit stops: " +
		"on this host a crashing program's memory is sent to the host's core collector, and CYFR cannot prevent it"
}
