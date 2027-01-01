// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

/// As the framework's own stands at a window: it answers what AppKit asks.
@MainActor private final class Own: NSObject, NSWindowDelegate {
  func windowShouldClose(_: NSWindow) -> Bool { false }
}

private let room: CGFloat = 200

@MainActor private func holds(_ is_so: Bool, _ what: String) {
  guard !is_so else { return print("ok  \(what)") }
  print("not so: \(what)")
  exit(1)
}

@main struct Tries {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.accessory)
    let own = Own()
    let window = NSWindow(
      contentRect: NSRect(x: 100, y: 60, width: 520, height: 640),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    (window.isReleasedWhenClosed, window.delegate) = (false, own)
    window.orderFrontRegardless()

    let places = Places(window, room)
    window.performClose(nil)
    holds(window.isVisible, "the one before is asked whether the window closes")
    let sheet = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 486, height: 300), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.beginSheet(sheet)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 2))
    let title = window.frame.minY + window.contentLayoutRect.maxY
    let begins = title - sheet.frame.maxY
    holds(
      sheet.isVisible && (room...room + 5).contains(begins),
      "a sheet begins \(room) points under the title, and here \(begins)")
    window.endSheet(sheet)
    places.ends()
    holds(window.delegate === own, "the one before is there again")

    // One question goes as the next one comes, whichever of the two is first.
    for isFirst in [true, false] {
      let both = [Places(window, room), Places(window, room)]
      for it in isFirst ? both : both.reversed() { it.ends() }
      holds(window.delegate === own, "it is there again after two, the first ending \(isFirst ? "first" : "last")")
    }
  }
}
