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

/// What a window list says of `window`.
func its(_ window: [String: Any], _ key: CFString) -> String {
  window[key as String].map { "\($0)" } ?? ""
}

/// The windows on the screen, the one in front first.
func windows() -> [[String: Any]] {
  CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
}

/// The window that takes a press there, and the program it is of. The Dock and the
/// system have some over the whole screen that take none.
func window(at: CGPoint) -> String {
  let under = windows().first { window in
    let box = window[kCGWindowBounds as String] as? NSDictionary
    let rect = box.flatMap { CGRect(dictionaryRepresentation: $0) }
    return rect?.contains(at) == true
      && !["Dock", "Window Server"].contains(its(window, kCGWindowOwnerName))
  }
  return under.map { "\"\(its($0, kCGWindowName))\" of \(its($0, kCGWindowOwnerName))" } ?? "nothing"
}

guard AXIsProcessTrusted() else { fatalError("it is not let control this computer") }
switch said.first {
case "windows":
  // Those of a program, by its process, that can be seen.
  for window in windows()
  where its(window, kCGWindowOwnerPID) == "\(Int(numbers[0]))" && its(window, kCGWindowAlpha) != "0" {
    print(its(window, kCGWindowNumber), its(window, kCGWindowName))
  }
case "press", "menu":
  let at = CGPoint(x: numbers[0], y: numbers[1])
  let button = said.first == "menu" ? CGMouseButton.right : .left
  print(window(at: at))
  let kinds: [CGEventType] =
    button == .left ? [.leftMouseDown, .leftMouseUp] : [.rightMouseDown, .rightMouseUp]
  for kind in [.mouseMoved] + kinds {
    posts(CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: button))
  }
case "goes":
  // To a program, by its process, as by the Dock.
  let way = ProcessInfo.processInfo.environment["WAY"] ?? "activate"
  let pid = pid_t(numbers[0])
  var did = "?"
  if way == "activate" { did = "\(NSRunningApplication(processIdentifier: pid)?.activate() as Any)" }
  if way == "all" { did = "\(NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows]) as Any)" }
  if way == "ax" { did = "\(AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue).rawValue)" }
  FileHandle.standardError.write(Data("TRACE hand \(way) \(did) front \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)\n".utf8))
case "reads":
  // As a screen reader presses the list that is in a program's windows, by no
  // pointer and no key.
  let program = AXUIElementCreateApplication(pid_t(numbers[0]))
  let has = { (one: AXUIElement, what: String) -> CFTypeRef? in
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
    if has(one, kAXRoleAttribute) as? String == kAXPopUpButtonRole {
      AXUIElementPerformAction(one, kAXPressAction as CFString)
      print("pressed")
      break
    }
    all += has(one, kAXChildrenAttribute) as? [AXUIElement] ?? []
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
    windows PID, press X Y, menu X Y, key, down, again or up, and a or enter, goes PID, reads PID, close PID \
    or quit PID
    """)
}
