// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package role

import (
	"errors"
	"fmt"
	"io"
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
// with no keeper's channel; its runners end with the role. The role's
// standard input stands for that channel: its end, or a failed read, is the
// channel lost, and the role ends as a shipped role ends at its channel's
// loss. Whatever started the role holds its input, so the role and its
// runners end with it, a test suite that dies among them. The test build
// binds loopback alone: its test control is unsigned, and lists and retires
// runners for whoever reaches it.
func openKeeper(_ string, args []string, s Settings, _ *Log, stdin io.Reader) (keeperOf, int, string) {
	if ip, err := netip.ParseAddr(s.Bind); err != nil || !ip.IsLoopback() {
		return keeperOf{}, ExitConfig, "LOCUS_RUNTIME_BIND=" + s.Bind + " is not a loopback address: the test build's runtime role, whose test control is unsigned, binds loopback alone"
	}
	launcher := runtime.NewDirectLauncher(args[1])
	lost := make(chan struct{})
	var cause error
	go func() {
		if _, err := io.Copy(io.Discard, stdin); err != nil {
			cause = fmt.Errorf("its standard input failed: %w", err)
		} else {
			cause = errors.New("its standard input ended")
		}
		close(lost)
	}()
	// cause is written before lost closes, and read only after it has.
	return keeperOf{keeper: launcher, lost: lost, cause: func() error { return cause }, close: launcher.Close}, 0, ""
}
