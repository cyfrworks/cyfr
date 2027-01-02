// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Package version carries the CLI's build identity, injected via -ldflags.
package version

// Version is the release version, e.g. "0.6.0" or "0.6.0-alpha.1"; "dev" for
// local builds.
var Version = "dev"
