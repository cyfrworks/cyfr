// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build cyfr_v2

package scaffold

// Folders are the folders at a project's root that managed files lie under.
var Folders = []string{"wit"}

// Guides are the guides the scaffold ships at a project's root: none.
var Guides []string

// isManagedAqua reports whether path is a shipped Aqua file: none is in a
// project, since CYFR's image has them.
func isManagedAqua(string) bool { return false }

// holdsManagedAqua reports whether dir is a folder on the way to one.
func holdsManagedAqua(string) bool { return false }
