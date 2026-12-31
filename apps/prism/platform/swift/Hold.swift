// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// A window that takes nothing while another one asks. What AppKit has for it is
// a sheet, which lies over whatever else belongs to the window too, and takes
// the presses of that.

/// The program's own window at an address, which is compared and never
/// followed.
@MainActor func own(_ window: UInt) -> NSWindow? {
  NSApplication.shared.windows.first {
    UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) == window
  }
}

/// What keeps its events from the window that is held.
@MainActor private var holding: Any?

private let pressed: NSEvent.EventTypeMask = [
  .leftMouseDown, .leftMouseUp, .leftMouseDragged,
  .rightMouseDown, .rightMouseUp, .rightMouseDragged,
  .otherMouseDown, .otherMouseUp, .otherMouseDragged,
  .mouseMoved, .scrollWheel, .gesture, .magnify, .rotate, .swipe, .smartMagnify, .pressure,
  .keyDown, .keyUp, .flagsChanged,
]

/// Has the program's window at the address `window` take no pointer and no key,
/// or take them again. One is held at a time. It is called on the main thread.
@_cdecl("prism_window_hold")
func windowHold(_ window: UInt, _ isHeld: Bool) {
  MainActor.assumeIsolated {
    if let held = holding { NSEvent.removeMonitor(held) }
    holding = nil
    guard isHeld, let number = own(window)?.windowNumber else { return }
    holding = NSEvent.addLocalMonitorForEvents(matching: pressed) {
      $0.windowNumber == number ? nil : $0
    }
  }
}
