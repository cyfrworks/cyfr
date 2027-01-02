// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit
import WebKit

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
  return !isOf(window, asking) && !(window is NSSavePanel)
}

/// Whether `window` is the one that asks or a sheet on it, or on a sheet there:
/// so the system lays its own question for a passkey. A page can lay none on
/// another window than its own.
@MainActor private func isOf(_ window: NSWindow, _ asking: UInt) -> Bool {
  address(under(window)) == asking
}

/// The window that `window` lies on as a sheet, or itself.
@MainActor private func under(_ window: NSWindow) -> NSWindow {
  sequence(first: window, next: \.sheetParent).reduce(window) { $1 }
}

/// Closes what belongs to a window that is held, such as the one a day is chosen
/// in, which a page's script can have WebKit open too: it would lie over the
/// window that asks.
@MainActor private func closeWhatIsHeld(_ asking: UInt) {
  for window in NSApplication.shared.windows
  where window.isVisible && belongsToWhatIsHeld(window, asking) {
    window.parent?.removeChildWindow(window)
    window.orderOut(nil)
    window.alphaValue = 1
  }
}

@MainActor private func belongsToWhatIsHeld(_ window: NSWindow, _ asking: UInt) -> Bool {
  guard let owner = window.parent, !isOf(window, asking) else { return false }
  return address(owner) != asking && !(window is NSSavePanel)
}

/// Whoever is told of each window of the program's that is brought up to date,
/// which AppKit does with one before it comes on the screen. A page may have one
/// opened again and again.
@MainActor private var looking: (any NSObjectProtocol)?

/// The window that asks, by its address, or 0.
@MainActor private var asks: UInt = 0

/// The window that a window of the system's belongs to: the one that asks, and
/// where none does the one in front, or any that is to be seen. It is no sheet, which
/// goes with what it asks.
@MainActor func askingWindow() -> NSWindow? {
  let all = NSApplication.shared.windows
  return all.first { address($0) == asks } ?? NSApplication.shared.keyWindow.map(under)
    ?? all.first { $0.isVisible }
}

/// When the window that asks was last pressed for a menu, as events tell the time.
@MainActor private var pressedAt: TimeInterval = 0

/// The list or the menu that is open in the program. AppKit runs a loop of its
/// own for one: it is no window that belongs to another, and no monitor hears
/// what is pressed there.
@MainActor private var menu: NSMenu?

/// What was taken out of one that goes, for as long as it is open.
@MainActor private var taken: [NSMenuItem] = []

/// Whether a list is open that belongs to a page in `window`. WebKit says so to
/// nobody, but lays a plain view into the web view that a list is opened from, for
/// as long as it is open.
@MainActor private func hasListOpen(_ window: NSWindow) -> Bool {
  var views = [window.contentView].compactMap { $0 }
  while let view = views.popLast() {
    if view is WKWebView, view.subviews.contains(where: { type(of: $0) == NSView.self }) {
      return true
    }
    views += view.subviews
  }
  return false
}

/// Whether the menu that begins now is the window's that asks: a list that is
/// opened from its page alone, by whatever asks for one, or what a press for a
/// menu there brings a moment later. A page's script needs no press for a list.
/// Should WebKit lay no such view there one day, or always one, no list is taken
/// for the asking window's: its own goes then too.
///
/// One limit: what comes in the second after a press for a menu on the asking
/// window passes for that menu. A menu that a page had been pressed for before,
/// and held back until then, stands over the asking window until its person
/// presses beside it. So would a page's list, should WebKit lay no such view.
@MainActor private func isOfWhatAsks() -> Bool {
  let (its, others) = (NSApplication.shared.windows).reduce(into: (false, false)) { has, window in
    guard hasListOpen(window) else { return }
    if address(window) == asks { has.0 = true } else { has.1 = true }
  }
  let isPressed = ProcessInfo.processInfo.systemUptime - pressedAt < 1
  pressedAt = 0
  return !others && (its || isPressed)
}

/// Has a list or a menu go that opens while a window asks and is not that
/// window's. The program's own menu says nothing of a page's, and has what copies
/// and pastes.
@MainActor private let hearsOfMenus: Void = {
  let center = NotificationCenter.default
  center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { told in
    nonisolated(unsafe) let opened = told.object as? NSMenu
    MainActor.assumeIsolated {
      menu = opened
      guard asks != 0, !isOfWhatAsks(), opened !== NSApplication.shared.mainMenu else { return }
      // It cannot be closed before it is open. Empty, it shows nothing.
      taken = opened?.items ?? []
      opened?.removeAllItems()
      DispatchQueue.main.async { opened?.cancelTrackingWithoutAnimation() }
    }
  }
  center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { told in
    nonisolated(unsafe) let ended = told.object as? NSMenu
    MainActor.assumeIsolated {
      let items = taken
      (menu, taken) = (nil, [])
      // Whoever opened it is told first that nothing was chosen, and WebKit may
      // have filled it anew by then.
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          if let ended, ended.items.isEmpty { items.forEach(ended.addItem) }
        }
      }
    }
  }
}()

/// Has the window at the address `asking` belong to no other: AppKit takes one
/// off the screen with the window it belongs to, and tells nobody. It is called on
/// the main thread.
@_cdecl("prism_window_stands_alone")
func windowStandsAlone(_ asking: UInt) {
  MainActor.assumeIsolated {
    let window = NSApplication.shared.windows.first { address($0) == asking }
    window.flatMap { $0.parent?.removeChildWindow($0) }
  }
}

/// Shows the window at the address `asking`, over the one at `below` where that is
/// not 0, and gives it the keyboard. It belongs to that one from then: AppKit shows
/// a window as it is tied to another, and may have it on no screen where the other
/// is in the Dock. It is called on the main thread, once the other is back.
@_cdecl("prism_window_shows_over")
func windowShowsOver(_ asking: UInt, _ below: UInt) {
  MainActor.assumeIsolated {
    let all = NSApplication.shared.windows
    guard let window = all.first(where: { address($0) == asking }) else { return }
    all.first { address($0) == below }?.addChildWindow(window, ordered: .above)
    window.makeKeyAndOrderFront(nil)
  }
}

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
      forName: NSWindow.didUpdateNotification, object: nil, queue: nil
    ) {
      let comes = $0.object as? NSWindow
      MainActor.assumeIsolated {
        guard let comes, belongsToWhatIsHeld(comes, asking) else { return }
        // Nothing of it is seen, and it is closed once it is all there.
        comes.alphaValue = 0
        DispatchQueue.main.async {
          MainActor.assumeIsolated { if asks == asking { closeWhatIsHeld(asking) } }
        }
      }
    }
    holding = NSEvent.addLocalMonitorForEvents(matching: pressed) { event in
      let (number, at) = (event.windowNumber, event.timestamp)
      let isForMenu =
        event.type == .rightMouseDown
        || event.type == .leftMouseDown && event.modifierFlags.contains(.control)
      return MainActor.assumeIsolated {
        guard !isHeld(number, asking) else { return true }
        if isForMenu { pressedAt = at }
        return false
      } ? nil : event
    }
  }
}
