// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix && !cyfr_v2

package cmd

import "github.com/cyfr/codex/internal/shell"

// saysOpen has the docker of setup's work answer for the CYFR it started.
func (p workProject) saysOpen() {}

// setsUp is the app's Set up and start of the folder, and the setup token its
// CYFR then has.
func (p workProject) setsUp() string {
	p.t.Helper()
	if err := setUpHere(p.t.Context(), shell.NewWork(p.t.Context()), p.project, func(string) {}); err != nil {
		p.t.Fatal(err)
	}
	token, _ := parseEnvFile(readEnv(p.t, p.project)).value(setupTokenVar)
	return token
}
