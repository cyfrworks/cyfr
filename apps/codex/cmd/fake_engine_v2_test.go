// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import (
	"context"
	"os"
	"path/filepath"
	"strings"

	"github.com/cyfr/codex/internal/access"
)

// homeState is what a test says of the home itself: homeFresh, that it is a
// new one, with no database.
type homeState struct{ homeFresh bool }

// MakeSetupLink asks the scenario's docker as the engine does.
func (e *fakeEngine) MakeSetupLink(ctx context.Context) (access.Result, error) {
	return fakeRunner{}.Run(ctx, access.Call{Args: append(access.ContainerRun("--rm", "--log-driver", "none", stackImage), access.Ask("setup-link")...)})
}

// PlaceHome writes nothing. The home is a new one where the scenario says so
// (homeFresh), or its log says that no one is set up on it: it then makes its
// setup link of the token the scenario's .env has, or of one of its own.
func (e *fakeEngine) PlaceHome(context.Context) (bool, error) {
	if e.s.homeFresh {
		return true, nil
	}
	fake := os.Getenv("FAKE_DOCKER_DIR")
	log, _ := os.ReadFile(filepath.Join(fake, "logs.out"))
	if !strings.Contains(string(log), notSetUpMarker) || strings.Contains(string(log), setUpMarker) {
		return false, nil
	}
	token := envAssignments(filepath.Join(e.dir, ".env"))[setupTokenVar]
	if len(token) != 64 {
		token = strings.Repeat("5e", 32)
	}
	return true, os.WriteFile(filepath.Join(fake, "setup-link.out"), []byte("http://localhost/setup#"+token+"\n"), 0o600)
}
