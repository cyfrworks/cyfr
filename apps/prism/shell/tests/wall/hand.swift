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
  // Those of a program, by its process, that can be seen.
  let all = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
  for window in all as? [[String: Any]] ?? [] {
    let its = { (key: CFString) in window[key as String].map { "\($0)" } ?? "" }
    guard its(kCGWindowOwnerPID) == "\(Int(numbers[0]))", its(kCGWindowAlpha) != "0" else { continue }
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
case "reads":
  // As a screen reader presses the list that is in a program's windows, by no
  // pointer and no key.
  let program = AXUIElementCreateApplication(pid_t(numbers[0]))
  let its = { (one: AXUIElement, what: String) -> CFTypeRef? in
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(one, what as CFString, &value)
    return value
  }
  for says in ["AXEnhancedUserInterface", "AXManualAccessibility"] {
    AXUIElementSetAttributeValue(program, says as CFString, kCFBooleanTrue)
  }
  sleep(1)
  var all = [program]
  while let one = all.popLast() {
    if its(one, kAXRoleAttribute) as? String == kAXPopUpButtonRole {
      AXUIElementPerformAction(one, kAXPressAction as CFString)
      print("pressed")
      break
    }
    all += its(one, kAXChildrenAttribute) as? [AXUIElement] ?? []
  }
case "key", "down", "again", "up":
  let key: CGKeyCode = said.last == "enter" ? 36 : 0
  if said.first != "up" {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true)
    // One that is held down says so again and again.
    event?.setIntegerValueField(.keyboardEventAutorepeat, value: said.first == "again" ? 1 : 0)
    posts(event)
  }
  if said.first == "key" || said.first == "up" {
    posts(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false))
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
case "quit":
  // As the Dock does.
  let program = NSRunningApplication(processIdentifier: pid_t(numbers[0]))
  guard program?.terminate() == true else { fatalError("nobody is asked to quit") }
default:
  fatalError(
    """
    windows PID, press X Y, menu X Y, key, down, again or up, and a or enter, reads PID, close PID \
    or quit PID
    """)
}
