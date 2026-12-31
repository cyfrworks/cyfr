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
    guard let owner = window.parent, address(owner) != asking else { continue }
    owner.removeChildWindow(window)
    window.orderOut(nil)
  }
}

/// Whoever is told each time the program has been through its events.
@MainActor private var looking: (any NSObjectProtocol)?

/// The window that asks, by its address, or 0.
@MainActor private var asks: UInt = 0

/// When the window that asks was last pressed, as events tell the time.
@MainActor private var pressedAt: TimeInterval = 0

/// The list or the menu that is open in the program. AppKit runs a loop of its
/// own for one: it is no window that belongs to another, and no monitor hears
/// what is pressed there.
@MainActor private var menu: NSMenu?

/// Has a list or a menu go that opens while a window asks and is not that
/// window's. AppKit does not say whose it is, and a page may have WebKit open one
/// long after the press it is for. So one is taken for the asking window's only
/// where that was pressed a moment ago, and once for each press. The program's own
/// menu says nothing of a page's, and has what copies and pastes.
@MainActor private let hearsOfMenus: Void = {
  let center = NotificationCenter.default
  center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { told in
    nonisolated(unsafe) let opened = told.object as? NSMenu
    MainActor.assumeIsolated {
      menu = opened
      let isIts = ProcessInfo.processInfo.systemUptime - pressedAt < 1
      pressedAt = 0
      guard asks != 0, !isIts, opened !== NSApplication.shared.mainMenu else { return }
      // It cannot be closed before it is open.
      DispatchQueue.main.async { opened?.cancelTrackingWithoutAnimation() }
    }
  }
  center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { _ in
    MainActor.assumeIsolated { menu = nil }
  }
}()

/// Has every window of the program's but the one at the address `asking` take no
/// pointer and no key and have none of its own, or none of them where that is 0.
/// It is called on the main thread.
@_cdecl("prism_windows_hold")
func windowsHold(_ asking: UInt) {
  MainActor.assumeIsolated {
    _ = hearsOfMenus
    if let held = holding { NSEvent.removeMonitor(held) }
    holding = nil
    if let told = looking { NotificationCenter.default.removeObserver(told) }
    looking = nil
    let isAnother = asks != asking
    asks = asking
    guard asking != 0 else { return }
    if isAnother {
      pressedAt = 0
      menu?.cancelTrackingWithoutAnimation()
    }
    closeWhatIsHeld(asking)
    looking = NotificationCenter.default.addObserver(
      forName: NSApplication.didUpdateNotification, object: nil, queue: nil
    ) { _ in MainActor.assumeIsolated { closeWhatIsHeld(asking) } }
    holding = NSEvent.addLocalMonitorForEvents(matching: pressed) { event in
      let (number, at) = (event.windowNumber, event.timestamp)
      let isPress = [.leftMouseDown, .rightMouseDown, .keyDown].contains(event.type)
      return MainActor.assumeIsolated {
        guard !isHeld(number, asking) else { return true }
        if isPress { pressedAt = at }
        return false
      } ? nil : event
    }
  }
}
