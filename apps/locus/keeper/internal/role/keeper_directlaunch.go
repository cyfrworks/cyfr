// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build directlaunch

package role

import (
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/cyfr/locus/keeper/internal/builds"
	"github.com/cyfr/locus/keeper/internal/runtime"
	"github.com/cyfr/locus/keeper/internal/wire/locushomes"
)

// Usage is the role subcommand's usage line in the test build.
const Usage = "cyfr-locus role runtime --runner PATH --locus DIR | cyfr-locus role builds --locus DIR"

// keeperArgs is whether what follows the role's name is what the test
// build takes: --locus and the absolute path of the Locus folder its homes
// have their files in, and for the runtime --runner and the runner program's
// absolute path before it. The test build has no backends role: no core
// test starts it (they speak to a scripted backends), so it has no direct
// launcher.
func keeperArgs(name string, args []string) bool {
	switch {
	case name == "backends":
		return false
	case name == "runtime":
		if len(args) < 2 || args[0] != "--runner" || !filepath.IsAbs(args[1]) {
			return false
		}
		args = args[2:]
	}
	return len(args) == 2 && args[0] == "--locus" && filepath.IsAbs(args[1])
}

// openKeeper opens the test build's keeper: the role's direct launcher,
// with no keeper's channel. The runtime's runs the runner program the flag
// names as plain children of the role, which end with the role; builds'
// runs each build as one, its home under the role's TMPDIR, and ends every
// build still running, its group and its home, as the role ends. The role's
// standard input stands for that channel: its end, or a failed read, is the
// channel lost, and the role ends as a shipped role ends at its channel's
// loss. Whatever started the role holds its input, so the role ends with
// it, a test suite that dies among them. A test build binds loopback
// alone, since nothing it runs is isolated from anything.
func openKeeper(name string, args []string, s roleSettings, _ *Log, stdin io.Reader) (keeperOf, int, string) {
	bind, _ := s.listen()
	if ip, err := netip.ParseAddr(bind); err != nil || !ip.IsLoopback() {
		if name == "builds" {
			return keeperOf{}, ExitConfig, "LOCUS_BUILDS_BIND=" + bind + " is not a loopback address: the test build's builds role binds loopback alone"
		}
		return keeperOf{}, ExitConfig, "LOCUS_RUNTIME_BIND=" + bind + " is not a loopback address: the test build's runtime role binds loopback alone"
	}
	var k keeperOf
	if name == "builds" {
		launcher := builds.NewDirectLauncher(os.TempDir(), locushomes.Folder(args[1]))
		k.builds, k.close = launcher, launcher.Close
	} else {
		launcher := runtime.NewDirectLauncher(args[1], locushomes.Folder(args[3]))
		k.runtime, k.close = launcher, launcher.Close
	}
	// The role's output may end with its input, as a Port's close ends both:
	// SIGPIPE is taken to a channel nobody reads, so a write to it fails
	// rather than ending the role, and the role goes on to its keeper's close
	// and ends every runner and build. It is caught, not ignored, so every
	// runner and build starts with its default disposition, as the shipped
	// keeper's spawns do.
	signal.Notify(make(chan os.Signal, 1), syscall.SIGPIPE)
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
	k.lost, k.cause = lost, func() error { return cause }
	return k, 0, ""
}
