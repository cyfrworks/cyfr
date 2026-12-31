// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// A person's hand and eye on a Mac, for wall.rs: what is on the screen, and a
// press, a key and a window's own button as the system's input. Whoever runs
// it has to be let control the computer (System Settings, Accessibility).

let said = CommandLine.arguments.dropFirst()
let numbers = said.dropFirst().compactMap { Double($0) }

func posts(_ event: CGEvent?) {
  event?.post(tap: .cghidEventTap)
  usleep(50_000)
}

guard AXIsProcessTrusted() else { fatalError("it is not let control this computer") }
switch said.first {
case "windows":
  // All of them in front to back, but what the system itself draws there: the
  // pointer and the menu bar.
  let all = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
  for window in all as? [[String: Any]] ?? [] {
    let its = { (key: CFString) in window[key as String].map { "\($0)" } ?? "" }
    guard its(kCGWindowOwnerName) != "Window Server" else { continue }
    print(its(kCGWindowNumber), its(kCGWindowOwnerPID), its(kCGWindowOwnerName), its(kCGWindowName))
  }
case "press":
  let at = CGPoint(x: numbers[0], y: numbers[1])
  for kind in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
    posts(CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: .left))
  }
case "key":
  // The one that has the A.
  for isDown in [true, false] {
    posts(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: isDown))
  }
case "close":
  let program = AXUIElementCreateApplication(pid_t(numbers[0]))
  var windows: CFTypeRef?
  AXUIElementCopyAttributeValue(program, kAXWindowsAttribute as CFString, &windows)
  for window in windows as? [AXUIElement] ?? [] {
    var button: CFTypeRef?
    AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &button)
    if let button { AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) }
  }
default: fatalError("windows, press X Y, key or close PID")
}
