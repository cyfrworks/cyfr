// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import Foundation

/// Has `does` done by the run loop itself, in the turn after this one. A block
/// of the main queue would hold back every other of that queue for as long as it
/// takes, and a menu takes as long as it is open.
@_cdecl("prism_run_later")
func runLater(_ does: @escaping @Sendable @convention(c) () -> Void) {
  RunLoop.main.perform { does() }
  CFRunLoopWakeUp(CFRunLoopGetMain())
}
