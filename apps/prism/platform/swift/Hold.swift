// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// The program's windows take nothing while one of them asks. What AppKit has
// for a window that takes nothing is a sheet, which lies over whatever else
// belongs to that window too, and takes the presses of that.

@MainActor func address(_ window: NSWindow) -> UInt {
  UInt(bitPattern: Unmanaged.passUnretained(window).toOpaque())
}

/// What keeps their events from the windows that are held.
@MainActor private var holding: Any?

private let pressed: NSEvent.EventTypeMask = [
  .leftMouseDown, .leftMouseUp, .leftMouseDragged,
  .rightMouseDown, .rightMouseUp, .rightMouseDragged,
  .otherMouseDown, .otherMouseUp, .otherMouseDragged,
  .mouseMoved, .scrollWheel, .gesture, .magnify, .rotate, .swipe, .smartMagnify, .pressure,
  .keyDown, .keyUp, .flagsChanged,
]

/// Whether the program's window `number` takes nothing while the one at the
/// address `asking` asks: each other does, one that WebKit made for a page among
/// them. A panel to pick or save files in is the host's own, and has to be
/// answered before anything else can be.
@MainActor private func isHeld(_ number: Int, _ asking: UInt) -> Bool {
  guard let window = NSApplication.shared.window(withWindowNumber: number) else { return false }
  return address(window) != asking && !(window is NSSavePanel)
}

/// Closes what belongs to a window that is held, such as the one a day is chosen
/// in, which a page's script can have WebKit open too: it would lie over the
/// window that asks.
@MainActor private func closeWhatIsHeld(_ asking: UInt) {
  for window in NSApplication.shared.windows
  where window.isVisible && address(window) != asking && !(window is NSSavePanel) {
    guard let owner = window.parent else { continue }
    owner.removeChildWindow(window)
    window.orderOut(nil)
  }
}

/// Whoever is told each time the program has been through its events.
@MainActor private var looking: (any NSObjectProtocol)?

/// Has every window of the program's but the one at the address `asking` take no
/// pointer and no key and have none of its own, or none of them where that is 0.
/// It is called on the main thread.
@_cdecl("prism_windows_hold")
func windowsHold(_ asking: UInt) {
  MainActor.assumeIsolated {
    if let held = holding { NSEvent.removeMonitor(held) }
    holding = nil
    if let told = looking { NotificationCenter.default.removeObserver(told) }
    looking = nil
    guard asking != 0 else { return }
    closeWhatIsHeld(asking)
    looking = NotificationCenter.default.addObserver(
      forName: NSApplication.didUpdateNotification, object: nil, queue: nil
    ) { _ in MainActor.assumeIsolated { closeWhatIsHeld(asking) } }
    holding = NSEvent.addLocalMonitorForEvents(matching: pressed) { event in
      let number = event.windowNumber
      return MainActor.assumeIsolated { isHeld(number, asking) } ? nil : event
    }
  }
}
