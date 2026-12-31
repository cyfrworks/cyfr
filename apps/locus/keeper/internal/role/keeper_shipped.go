// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package role

import (
	"io"

	"github.com/cyfr/locus/keeper/internal/backends"
	"github.com/cyfr/locus/keeper/internal/builds"
	"github.com/cyfr/locus/keeper/internal/keeperclient"
	"github.com/cyfr/locus/keeper/internal/runtime"
)

// Usage is the role subcommand's usage line.
const Usage = "cyfr-locus role runtime|builds|backends"

// keeperArgs is whether what follows the role's name is what the shipped
// binary takes: nothing, for either role.
func keeperArgs(_ string, args []string) bool { return len(args) == 0 }

// openKeeper opens the role's keeper: the keeper's channel on fd 3, which
// only cyfr-locus hands a role, and its client's attach socket; or the
// exit code and message of a boot that cannot have one. The role's standard
// input is never read: only the keeper's channel is the role's.
func openKeeper(name string, _ []string, s roleSettings, log *Log, _ io.Reader) (keeperOf, int, string) {
	if !keeperclient.Inherited() {
		return keeperOf{}, ExitConfig, "a Locus role runs only under cyfr-locus, which starts it with its channel on fd 3 (KEEPER_CHANNEL); fd 3 is not that channel. Start it through `cyfr-locus serve`."
	}
	client, err := keeperclient.Open(s.attach(), log)
	if err != nil {
		return keeperOf{}, ExitStart, "the " + name + " role's keeper client: " + err.Error()
	}
	return keeperOf{runtime: runtime.Keepers(client), builds: builds.Keepers(client), backends: backends.Keepers(client),
		lost: client.Lost(), cause: client.Cause, close: func() {}}, 0, ""
}
