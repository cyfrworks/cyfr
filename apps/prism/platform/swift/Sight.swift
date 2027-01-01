// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// The application's window out of its person's sight, while the program goes on.

/// Whoever waits for the window to leave the whole screen before it goes. One that
/// is taken away from there leaves the screen black behind it.
@MainActor private var leaves: (any NSObjectProtocol)?

@MainActor private func waitsNoMore() {
  if let told = leaves { NotificationCenter.default.removeObserver(told) }
  leaves = nil
}

/// Puts the program's window at the address `window` out of sight. It is called on
/// the main thread, and so is what has it be seen again.
@_cdecl("prism_window_hide")
func windowHide(_ window: UInt) {
  MainActor.assumeIsolated {
    waitsNoMore()
    guard let its = NSApplication.shared.windows.first(where: { address($0) == window }) else { return }
    guard its.styleMask.contains(.fullScreen) else { return its.orderOut(nil) }
    leaves = NotificationCenter.default.addObserver(
      forName: NSWindow.didExitFullScreenNotification, object: its, queue: nil
    ) { _ in
      MainActor.assumeIsolated {
        waitsNoMore()
        NSApplication.shared.windows.first { address($0) == window }?.orderOut(nil)
      }
    }
    its.toggleFullScreen(nil)
  }
}

/// The window is to be seen again: one that is on its way out of sight stays.
@_cdecl("prism_window_hide_no_more")
func windowHideNoMore() {
  MainActor.assumeIsolated { waitsNoMore() }
}

/// How the program's windows stand with the Dock that are on their way there, are
/// there or come from there, by their addresses. AppKit says of one that goes that it
/// is not there yet, and of one that comes back that it is so no more.
@MainActor private var inDock: [UInt: Bool] = [:]

@MainActor private let hearsOfTheDock: Void = {
  func hears(_ name: Notification.Name, _ then: @escaping @MainActor @Sendable (UInt) -> Void) {
    NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { told in
      let window = told.object as? NSWindow
      MainActor.assumeIsolated { if let window { then(address(window)) } }
    }
  }
  hears(NSWindow.willMiniaturizeNotification) { inDock[$0] = false }
  hears(NSWindow.didMiniaturizeNotification) { inDock[$0] = true }
  hears(NSWindow.didDeminiaturizeNotification) { inDock[$0] = nil }
  hears(NSWindow.willCloseNotification) { inDock[$0] = nil }
}()

/// Whether the program's window at the address `window` is in the Dock or goes there,
/// which is 1, or is on its way back, which is 2. It is called on the main thread, and
/// before the first window.
@_cdecl("prism_window_in_dock")
func windowInDock(_ window: UInt) -> UInt8 {
  MainActor.assumeIsolated {
    _ = hearsOfTheDock
    guard let isThere = inDock[window] else { return 0 }
    let its = NSApplication.shared.windows.first { address($0) == window }
    return isThere && its?.isMiniaturized == false ? 2 : 1
  }
}

/// Has the program be the one in front. A window of its that is on its way out of
/// the Dock has the keyboard only then. It is called on the main thread, as its
/// person presses for it.
@_cdecl("prism_program_comes_forward")
func programComesForward() {
  MainActor.assumeIsolated { NSApplication.shared.activate(ignoringOtherApps: true) }
}

/// Whether the window in front is another program's, as the window server has it. AppKit
/// says so only once the main thread has heard of it.
@_cdecl("prism_another_in_front")
func anotherInFront() -> Bool {
  let asked: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
  let all = CGWindowListCopyWindowInfo(asked, kCGNullWindowID) as? [[CFString: Any]] ?? []
  // From the front to the back. Bars, menus and the Dock lie on layers of their own.
  let front = all.first { $0[kCGWindowLayer] as? Int == 0 }
  let seen = all.filter { $0[kCGWindowLayer] as? Int == 0 }.prefix(3).map { "\($0[kCGWindowOwnerPID] ?? 0)/\($0[kCGWindowNumber] ?? 0)" }
  MainActor.assumeIsolated {
    FileHandle.standardError.write(Data("TRACE   me \(getpid()) windows \(seen) active \(NSApp.isActive) key \(NSApp.keyWindow?.windowNumber ?? -1) front \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)\n".utf8))
  }
  return front.map { $0[kCGWindowOwnerPID] as? pid_t != getpid() } ?? false
}
