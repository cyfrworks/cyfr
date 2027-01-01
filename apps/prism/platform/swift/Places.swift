// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

/// Stands in for the delegate of the window that asks, for as long as the Mac's
/// own is open on it, to have that begin `room` points under its title: over that
/// stands what it is for. Whatever else the window tells goes to the one before.
@MainActor
final class Places: NSObject, NSWindowDelegate {
  /// AppKit asks a delegate on the main thread alone, by methods that do not say so.
  private struct Before: @unchecked Sendable { let it: (any NSWindowDelegate)? }

  private let window: NSWindow
  private let room: CGFloat
  private nonisolated let before: Before

  init(_ window: NSWindow, _ room: CGFloat) {
    // The one of a question that goes at this moment may stand there still: it
    // is nobody to go back to.
    let stands = window.delegate as? Places
    (self.window, self.room) = (window, room)
    before = stands?.before ?? Before(it: window.delegate)
    super.init()
    window.delegate = self
  }

  func ends() {
    if window.delegate === self { window.delegate = before.it }
  }

  func window(_ window: NSWindow, willPositionSheet sheet: NSWindow, using rect: NSRect) -> NSRect {
    NSRect(x: rect.minX, y: rect.minY - room, width: rect.width, height: rect.height)
  }

  nonisolated override func responds(to asked: Selector!) -> Bool {
    super.responds(to: asked) || before.it?.responds(to: asked) ?? false
  }

  nonisolated override func forwardingTarget(for asked: Selector!) -> Any? { before.it }
}
