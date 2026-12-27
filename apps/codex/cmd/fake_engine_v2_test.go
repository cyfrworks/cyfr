// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package cmd

import "context"

// PlaceHome writes nothing, and answers that the home is one that ran.
func (e *fakeEngine) PlaceHome(context.Context) (bool, error) {
	e.s.logLine("place")
	return false, nil
}
