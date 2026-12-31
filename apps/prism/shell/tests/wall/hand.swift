// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// A person's hand and eye on a Mac, for tries.rs: what is on the screen, and a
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
  // Those of a program, by its process.
  let all = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
  for window in all as? [[String: Any]] ?? [] {
    let its = { (key: CFString) in window[key as String].map { "\($0)" } ?? "" }
    guard its(kCGWindowOwnerPID) == "\(Int(numbers[0]))" else { continue }
    print(its(kCGWindowNumber), its(kCGWindowName))
  }
case "press", "menu":
  let at = CGPoint(x: numbers[0], y: numbers[1])
  let button = said.first == "menu" ? CGMouseButton.right : .left
  let kinds: [CGEventType] =
    button == .left ? [.leftMouseDown, .leftMouseUp] : [.rightMouseDown, .rightMouseUp]
  for kind in [.mouseMoved] + kinds {
    posts(CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: button))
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
default: fatalError("windows PID, press X Y, menu X Y, key or close PID")
}
