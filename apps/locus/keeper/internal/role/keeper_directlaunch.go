// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package role

import (
	"net/netip"
	"path/filepath"

	"github.com/cyfr/locus/keeper/internal/runtime"
)

// Usage is the role subcommand's usage line in the test build.
const Usage = "cyfr-locus role runtime --runner PATH"

// keeperArgs is whether what follows the role's name is what the test
// build takes: --runner and the runner program's absolute path.
func keeperArgs(args []string) bool {
	return len(args) == 2 && args[0] == "--runner" && filepath.IsAbs(args[1])
}

// openKeeper opens the test build's keeper: the direct launcher, which
// runs the runner program the flag names as plain children of the role,
// with no keeper's channel; its runners end with the role. The test build
// binds loopback alone: its test control is unsigned, and lists and retires
// runners for whoever reaches it.
func openKeeper(_ string, args []string, s Settings, _ *Log) (keeperOf, int, string) {
	if ip, err := netip.ParseAddr(s.Bind); err != nil || !ip.IsLoopback() {
		return keeperOf{}, ExitConfig, "LOCUS_RUNTIME_BIND=" + s.Bind + " is not a loopback address: the test build's runtime role, whose test control is unsigned, binds loopback alone"
	}
	launcher := runtime.NewDirectLauncher(args[1])
	return keeperOf{keeper: launcher, lost: nil, cause: func() error { return nil }, close: launcher.Close}, 0, ""
}
