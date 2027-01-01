// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

/// What keeps an eye on what is pressed, until another does.
@MainActor private var seeing: Any?

/// When the newest press was, as events tell the time. WebKit has AppKit hand
/// out a key once more that a page made nothing of, whenever that page is done
/// with it: it is the same press.
@MainActor private var newest: TimeInterval = 0

/// The return, the space and the enter key, by where they are.
private let pressing: Set<UInt16> = [36, 49, 76]

/// Has `tells` called each time that a person presses in the program's window at
/// the address `window`, by the first button or by a key that presses what has
/// the keyboard. What an open menu takes is no such press, and a key that is held
/// down is one. It is called on the main thread, and so is `tells`.
@_cdecl("prism_window_presses")
func windowPresses(_ window: UInt, _ tells: @escaping @Sendable @convention(c) () -> Void) {
  MainActor.assumeIsolated {
    if let before = seeing { NSEvent.removeMonitor(before) }
    seeing = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { event in
      let (number, at) = (event.windowNumber, event.timestamp)
      let isPress =
        event.type == .leftMouseDown || pressing.contains(event.keyCode) && !event.isARepeat
      if isPress {
        MainActor.assumeIsolated {
          let its = NSApplication.shared.window(withWindowNumber: number)
          guard at > newest, let its, address(its) == window else { return }
          newest = at
          tells()
        }
      }
      return event
    }
  }
}
