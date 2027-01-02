// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// Plain text for whichever program is pasted to next.

/// What programs that keep what was on the clipboard know a secret by, as
/// nspasteboard.org has it: that it is one, and that it is not there for long.
private let marks = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"]

/// Puts text in the place of what is there. A secret is on this computer's alone, and
/// not on those of its person's other devices, and is there with its marks at once or not
/// at all.
///
/// AppKit keeps the text in this program's memory, also once something else is there.
/// Nothing here has it forget that: on some Macs it has a copy of its own, and on others
/// overwriting ours leaves this program nothing to paste.
@_cdecl("prism_copy")
func copy(_ text: UnsafeRawPointer, _ length: Int, _ isSecret: Bool) -> Bool {
  let item = NSPasteboardItem()
  let isMarked = !isSecret || marks.allSatisfy { item.setData(Data(), forType: .init($0)) }
  guard isMarked, item.setData(Data(bytes: text, count: length), forType: .string) else {
    return false
  }
  let board = NSPasteboard.general
  board.prepareForNewContents(with: isSecret ? .currentHostOnly : [])
  return board.writeObjects([item])
}
