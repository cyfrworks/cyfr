// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// Plain text for whichever program is pasted to next.

/// What programs that keep what was on the clipboard know a secret by, as
/// nspasteboard.org has it: that it is one, and that it is not there for long.
private let marks = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]

/// Puts text in the place of what is there. A secret is on this computer's alone, and
/// not on those of its person's other devices, and has its marks or is not there.
@_cdecl("prism_copy")
func copy(_ text: UnsafeRawPointer, _ length: Int, _ isSecret: Bool) -> Bool {
  let board = NSPasteboard.general
  board.prepareForNewContents(with: isSecret ? .currentHostOnly : [])
  let isMarked = !isSecret || marks.allSatisfy { board.setData(Data(), forType: .init($0)) }
  guard isMarked, board.setData(Data(bytes: text, count: length), forType: .string) else {
    board.clearContents()
    return false
  }
  return true
}
