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
  return address(window) != asking && !(window is NSSavePanel)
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
  guard let owner = window.parent, address(window) != asking else { return false }
  return address(owner) != asking && !(window is NSSavePanel)
}

/// Whoever is told of each window of the program's that is brought up to date,
/// which AppKit does with one before it comes on the screen. A page may have one
/// opened again and again.
@MainActor private var looking: (any NSObjectProtocol)?

/// The window that asks, by its address, or 0.
@MainActor private var asks: UInt = 0

/// When the window that asks was last pressed, as events tell the time.
@MainActor private var pressedAt: TimeInterval = 0

/// The list or the menu that is open in the program. AppKit runs a loop of its
/// own for one: it is no window that belongs to another, and no monitor hears
/// what is pressed there.
@MainActor private var menu: NSMenu?

/// How many answers in a row the page that is held still owes, each at once,
/// before nothing it was pressed for is to come any more.
@MainActor private var owes = 0

/// Asks the pages that are held until they owe nothing. A page answers after what
/// it was pressed for before, and one that keeps itself busy answers late. WebKit
/// hands it the next press of its person's only then, so once is not enough.
@MainActor private func settle(_ asking: UInt) {
  guard asks == asking, owes > 0 else { return }
  let held = NSApplication.shared.windows.filter { address($0) != asking }
  var views = held.compactMap(\.contentView)
  var page: WKWebView?
  while let view = views.popLast(), page == nil {
    page = view as? WKWebView
    views += view.subviews
  }
  guard let page else {
    owes = 0
    return
  }
  // What WebKit has for everybody lends the page a press of its person's with it.
  let runs = NSSelectorFromString("_evaluateJavaScriptWithoutUserGesture:completionHandler:")
  guard page.responds(to: runs) else { return }
  let asked = ProcessInfo.processInfo.systemUptime
  let answered: @convention(block) (Any?, NSError?) -> Void = { _, _ in
    MainActor.assumeIsolated {
      let isAtOnce = ProcessInfo.processInfo.systemUptime - asked < 0.1
      guard asks == asking else { return }
      owes = isAtOnce ? owes - 1 : answers
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
        MainActor.assumeIsolated { settle(asking) }
      }
    }
  }
  page.perform(runs, with: "0", with: answered)
}

private let answers = 5

/// Has a list or a menu go that opens while a window asks and is not that
/// window's. AppKit does not say whose it is, and a page may have WebKit open one
/// long after the press it is for. So one is taken for the asking window's where
/// that was pressed a moment ago, once for each press, and in any case once the
/// page that is held owes nothing: a screen reader presses by no event. The
/// program's own menu says nothing of a page's, and has what copies and pastes.
@MainActor private let hearsOfMenus: Void = {
  let center = NotificationCenter.default
  center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { told in
    nonisolated(unsafe) let opened = told.object as? NSMenu
    MainActor.assumeIsolated {
      menu = opened
      let isIts = ProcessInfo.processInfo.systemUptime - pressedAt < 1
      pressedAt = 0
      guard asks != 0, owes > 0, !isIts, opened !== NSApplication.shared.mainMenu else { return }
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
      owes = answers
      menu?.cancelTrackingWithoutAnimation()
      settle(asking)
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
      let isPress = [.leftMouseDown, .rightMouseDown, .keyDown].contains(event.type)
      return MainActor.assumeIsolated {
        guard !isHeld(number, asking) else { return true }
        if isPress { pressedAt = at }
        return false
      } ? nil : event
    }
  }
}
