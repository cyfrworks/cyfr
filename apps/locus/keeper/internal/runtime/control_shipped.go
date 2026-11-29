// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build !directlaunch

package runtime

import "net/http"

// testControls are the test control's routes: the shipped binary has none, and
// its listener answers their paths as it answers any unknown path.
var testControls map[string]func(*Service, http.ResponseWriter, *http.Request)
