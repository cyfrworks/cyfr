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

/// Has the program be the one in front. A window of its that is on its way out of
/// the Dock has the keyboard only then. It is called on the main thread, as its
/// person presses for it.
@_cdecl("prism_program_comes_forward")
func programComesForward() {
  MainActor.assumeIsolated { NSApplication.shared.activate(ignoringOtherApps: true) }
}
