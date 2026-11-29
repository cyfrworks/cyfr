// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package stage

import (
	"fmt"
	"os"
	"strings"

	"golang.org/x/sys/unix"

	"github.com/cyfr/locus/keeper/internal/logx"
)

// NoCoreDump is the core limit, soft and hard, of the keeper, of the
// guard and of every process either starts. The kernel (fs/coredump.c)
// writes no core file below a page, and pipes nothing to a piped
// core_pattern's collector, which runs as root on the host, at a soft
// limit of exactly 1: at 0 it would pipe the whole memory. A process
// without CAP_SYS_RESOURCE in the initial user namespace cannot raise the
// hard limit again.
var NoCoreDump = unix.Rlimit{Cur: 1, Max: 1}

// ForbidCoreDumps gives the calling process NoCoreDump, which every
// process it starts afterwards inherits. It fails where the hard limit is
// already below 1 and cannot be raised.
func ForbidCoreDumps() error {
	limit := NoCoreDump
	return unix.Setrlimit(unix.RLIMIT_CORE, &limit)
}

// StartWithoutCoreDumps is the first step of `serve` and `guard-control`:
// ForbidCoreDumps, refused with what an operator changes, and then one
// line on the host's core_pattern where the limit cannot keep a crashing
// process's memory from the host. It answers whether the start goes on.
func StartWithoutCoreDumps(log *logx.Logger) bool {
	if err := ForbidCoreDumps(); err != nil {
		log.Error("refusing to start: the container's hard core limit is 0 (%v), and CYFR needs to set it to 1 to keep a crashing program's memory from the host's core collector: "+
			"start the container with a core limit of 1, in compose's ulimits (as the shipped docker-compose.yml does), the engine's default-ulimits (daemon.json) or its own unit's LimitCORE", err)
		return false
	}
	pattern, err := os.ReadFile(CorePatternPath)
	if line := CorePatternLine(string(pattern), err); line != "" {
		log.Warn("%s", line)
	}
	return true
}

// CorePatternPath is the host's core_pattern, which no namespace has a
// copy of.
const CorePatternPath = "/proc/sys/kernel/core_pattern"

// CorePatternKind is what the kernel does with a dying process's memory
// under pattern, by its first byte as the kernel reads it: "pipe" (|), a
// collector the kernel starts, given nothing at NoCoreDump; "socket" (@),
// a collector listening there, given the memory whatever the limit; or
// "file", written nowhere below a page.
func CorePatternKind(pattern string) string {
	switch {
	case strings.HasPrefix(pattern, "|"):
		return "pipe"
	case strings.HasPrefix(pattern, "@"):
		return "socket"
	}
	return "file"
}

// CorePatternLine is the start's line on the host's core_pattern, read
// with err, or "": a pattern that names a socket, which no core limit
// stops, and a pattern that could not be read.
func CorePatternLine(pattern string, err error) string {
	if err != nil {
		return fmt.Sprintf("the host's kernel.core_pattern could not be read (%v): whether a crashing program's memory may be sent to the host's core collector is unknown", err)
	}
	pattern = strings.TrimSpace(pattern)
	if CorePatternKind(pattern) != "socket" {
		return ""
	}
	return "the host's kernel.core_pattern " + pattern + " names a socket, which no core limit stops: on this host a crashing program's memory may be sent to the host's core collector, and CYFR cannot prevent it; " +
		"a pipe (|) or file form of the host's kernel.core_pattern keeps it from the collector"
}
