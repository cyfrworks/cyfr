// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

package cmd

import (
	"errors"
	"time"
)

// boundGrace is how long a process its bound killed may take to be gone
// (runWithin).
const boundGrace = 10 * time.Second

// errOverran is a step its bound ended (runWithin).
var errOverran = errors.New("it did not finish within")
