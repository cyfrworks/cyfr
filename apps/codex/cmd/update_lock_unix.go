// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//go:build unix

package cmd

// updateLockPath is the lock one cyfr update at a time holds on this
// computer, apt's and /Applications' being the whole computer's, in its
// shared temporary folder, which every account may write and none may
// take from another (the sticky bit). The first update makes it readable
// by every account; every update, root's among them, opens it for reading
// only, never creating it where it is (access.TakeShared), which is all a
// lock needs. A variable so tests stand in for it.
var updateLockPath = "/var/tmp/cyfr-update.lock"
