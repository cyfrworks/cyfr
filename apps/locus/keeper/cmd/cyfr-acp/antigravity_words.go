// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build linux

package main

// agyRemoval is Antigravity's own command that removes a session, up to its
// full id, which comes after the flags. Google's page for it is "Managing
// conversations". The words are the program's, not CYFR's, held in this one
// file alone.
var agyRemoval = []string{"conversations", "clean", "--yes"}
