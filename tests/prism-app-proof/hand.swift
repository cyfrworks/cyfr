// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A person at a Mac, as `hand.py` is one at a Linux desktop, and told and
// answering the same way: they read what its programs tell assistive programs
// is on the screen, move the mouse there, press, and type. A role goes by the
// name that it has there. Beside that it says what a Mac's own services say of
// the screen, and has it locked.
//
//   ["windows"]    every window that came to be on the screen so far, by whose
//                  it is and what it is called
//   ["screen"]     whose windows are on the screen now
//   ["locked"]     whether the window server says that the screen is locked
//   ["locks"]      locks it, as the key for it does
//   ["writes", TEXT]
//                  types TEXT, wherever it goes
//   ["types", "a file's text", FILE]
//                  types what FILE holds, and Return
//   ["unheld"]     of each page's process of the app's, whether nothing holds it
//   ["before"]     whose window is in front, and whose lies where the mouse is,
//                  each with what it is called

import AppKit
import ApplicationServices
import Darwin
import os

struct Never: Error { let what: String }

let mostSeconds = 20.0
/// How long something has stood there before its person has read it. What the
/// app asks takes no press that comes sooner than that.
let readSeconds = 0.7

// ── what is on the screen ─────────────────────────────────────

struct Thing: Equatable {
  let role: String
  let text: String
  let box: CGRect
  var middle: CGPoint { CGPoint(x: box.midX, y: box.midY) }
}

func value<T>(_ of: AXUIElement, _ name: String) -> T? {
  var it: CFTypeRef?
  return AXUIElementCopyAttributeValue(of, name as CFString, &it) == .success ? it as? T : nil
}

func frame(_ of: AXUIElement) -> CGRect? {
  var (at, size) = (CGPoint.zero, CGSize.zero)
  var (one, two): (CFTypeRef?, CFTypeRef?)
  guard AXUIElementCopyAttributeValue(of, "AXPosition" as CFString, &one) == .success,
    AXUIElementCopyAttributeValue(of, "AXSize" as CFString, &two) == .success,
    let one, let two, AXValueGetValue(one as! AXValue, .cgPoint, &at),
    AXValueGetValue(two as! AXValue, .cgSize, &size)
  else { return nil }
  return CGRect(origin: at, size: size)
}

let roles = [
  "AXButton": "button", "AXHeading": "heading", "AXLink": "link", "AXStaticText": "text",
  "AXImage": "image", "AXTextArea": "entry", "AXTextField": "entry", "AXWindow": "frame",
  "AXMenuBarItem": "menu", "AXMenuItem": "menu item", "AXDisclosureTriangle": "summary",
]

func role(_ of: AXUIElement) -> String {
  let its: String = value(of, "AXRole") ?? ""
  switch value(of, "AXSubrole") ?? "" {
  case "AXSecureTextField": return "password text"
  case "AXSummary": return "summary"
  case "AXApplicationDialog", "AXApplicationAlertDialog": return "dialog"
  default: return roles[its] ?? its
  }
}

func words(_ of: AXUIElement) -> String? {
  ["AXTitle", "AXDescription", "AXValue"].lazy
    .compactMap { value(of, $0) as String? }.first { !$0.isEmpty }
}

/// What it is called, or else what it says. Of a field it is both.
func said(_ of: AXUIElement, _ role: String) -> String {
  let children: [AXUIElement] = value(of, "AXChildren") ?? []
  let its: String
  switch role {
  case "entry", "password text":
    let label: AXUIElement? = value(of, "AXTitleUIElement")
    let called = ["AXTitle", "AXDescription", "AXPlaceholderValue"].lazy
      .compactMap { value(of, $0) as String? }.first { !$0.isEmpty }
    let name = label.flatMap { words($0) ?? said($0, "heading") } ?? called ?? ""
    let holds: String = value(of, "AXValue") ?? ""
    its = name.contains(holds) ? name : "\(name) \(holds)"
  case "heading", "button", "link", "summary":
    its = words(of) ?? children.compactMap(words).joined(separator: " ")
  default:
    its = words(of) ?? ""
  }
  return its.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// The app's processes, asked of the system each time: a program without windows of its own is not told of the ones that come and go.
func app() -> [pid_t] {
  let (asks, says) = (Process(), Pipe())
  asks.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
  asks.arguments = ["-x", "prism"]
  asks.standardOutput = says
  try? asks.run()
  let said = String(decoding: says.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
  asks.waitUntilExit()
  return said.split(separator: "\n").compactMap { pid_t($0) }
}

/// Whoever goes by `name`: the app, one by what it is called, or `*`, whoever else has a window on the screen, since what the system itself asks is no program's that it lists.
func programs(_ name: String) -> [pid_t] {
  if name == "prism" { return app() }
  let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
  let owners = windows.filter { name == "*" || $0["kCGWindowOwnerName"] as? String == name }.compactMap { $0["kCGWindowOwnerPID"] as? pid_t }
  return Set(owners).subtracting(app()).sorted()
}

/// The menu that `program` has open, which no window of its own holds: it is asked what is there where the system has one of its menus on the screen.
func openMenu(_ program: pid_t) -> AXUIElement? {
  let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], 0) as? [[String: Any]] ?? []
  let menu = windows.first { $0["kCGWindowOwnerPID"] as? pid_t == program && $0["kCGWindowLayer"] as? Int == Int(CGWindowLevelForKey(.popUpMenuWindow)) }
  guard let bounds = menu?["kCGWindowBounds"], let box = CGRect(dictionaryRepresentation: bounds as! CFDictionary) else { return nil }
  var found: AXUIElement?
  AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(program), Float(box.midX), Float(box.midY), &found)
  while let at = found, value(at, "AXRole") != "AXMenu" { found = value(at, "AXParent") }
  return found
}

/// Everything of `name` that is showing, each before what it holds, as it is in its window.
func things(_ name: String) -> [Thing] {
  var found: [Thing] = []
  func looks(_ at: AXUIElement, _ window: CGRect, _ depth: Int) {
    let its = role(at)
    guard depth < 60, its != "AXMenuBar" else { return }
    if let box = frame(at), box.width > 0, box.height > 0 {
      if window.contains(CGPoint(x: box.midX, y: box.midY)) || its != "button" && window.intersects(box) {
        found.append(Thing(role: its, text: said(at, its), box: box))
      }
    }
    for child in value(at, "AXChildren") as [AXUIElement]? ?? [] { looks(child, window, depth + 1) }
  }
  for program in programs(name) {
    let its = AXUIElementCreateApplication(program)
    let windows: [AXUIElement] = value(its, "AXWindows") ?? []
    for window in windows.isEmpty ? value(its, "AXChildren") ?? [] : windows {
      if let box = frame(window) { looks(window, box, 0) }
    }
    if let menu = openMenu(program), let box = frame(menu) { looks(menu, box, 0) }
    // Of its menu in the system's bar, what each part is called: what is in one is on the screen once that is open.
    if let bar: AXUIElement = value(its, "AXMenuBar") {
      for part in value(bar, "AXChildren") as [AXUIElement]? ?? [] {
        if let box = frame(part) { found.append(Thing(role: role(part), text: said(part, role(part)), box: box)) }
      }
    }
  }
  return found
}

func shows(_ name: String) -> String {
  things(name).filter { !$0.text.isEmpty }.map { "\($0.role): \($0.text)" }.joined(separator: "\n")
}

/// What `look` finds, once it has found the same for as long as it takes to read.
func until<Found: Equatable>(_ what: String, _ look: () -> Found?) throws -> Found {
  let end = Date().addingTimeInterval(mostSeconds)
  var (before, since): (Found?, Date) = (nil, Date())
  while Date() < end {
    let found = look()
    if found != before { (before, since) = (found, Date()) }
    if let found, Date().timeIntervalSince(since) >= readSeconds { return found }
    usleep(100_000)
  }
  throw Never(what: what)
}

// ── the mouse and the keyboard ────────────────────────────────

let source = CGEventSource(stateID: .hidSystemState)

func mouse(_ kind: CGEventType, _ at: CGPoint) {
  CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: at, mouseButton: .left)?
    .post(tap: .cghidEventTap)
  usleep(60_000)
}

var pressedLast = CGPoint.zero
func traces() -> String {
  var out: [String] = []
  let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], 0) as? [[String: Any]] ?? []
  let under = windows.filter { CGRect(dictionaryRepresentation: $0["kCGWindowBounds"] as! CFDictionary)!.contains(pressedLast) }
  out.append("at \(Int(pressedLast.x)),\(Int(pressedLast.y)) lie " + under.map { "\($0["kCGWindowOwnerName"] ?? "?")/\($0["kCGWindowOwnerPID"] ?? "?")/layer \($0["kCGWindowLayer"] ?? "?")/\($0["kCGWindowName"] ?? "")" }.joined(separator: ", "))
  let focused: AXUIElement? = value(AXUIElementCreateSystemWide(), "AXFocusedApplication")
  var pid: pid_t = 0
  if let focused { AXUIElementGetPid(focused, &pid) }
  out.append("the keyboard is at \(pid) \(NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?")")
  for program in app() {
    let its = NSRunningApplication(processIdentifier: program)
    let front: Bool = value(AXUIElementCreateApplication(program), "AXFrontmost") ?? false
    let all: [AXUIElement] = value(AXUIElementCreateApplication(program), "AXWindows") ?? []
    let said = all.map { "\(value($0, "AXTitle") as String? ?? "") main \(value($0, "AXMain") as Bool? ?? false) focused \(value($0, "AXFocused") as Bool? ?? false)" }
    out.append("prism \(program) active \(its?.isActive ?? false) policy \(its?.activationPolicy.rawValue ?? -1) launched \(its?.isFinishedLaunching ?? false) front \(front) windows [\(said.joined(separator: "; "))]")
  }
  return out.joined(separator: " || ")
}

func press(_ at: CGPoint) {
  pressedLast = at
  mouse(.mouseMoved, at)
  usleep(100_000)
  mouse(.leftMouseDown, at)
  mouse(.leftMouseUp, at)
}

/// The key of each letter on an American keyboard. A field for a password takes keys and no text.
let keys: [Character: CGKeyCode] = [
  "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
  "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
  "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
  "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
  "m": 46, ".": 47, " ": 49, "`": 50,
]
let shifted: [Character: Character] = [
  "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
  "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".",
  "?": "/", "~": "`",
]
let named: [String: CGKeyCode] = ["Return": 36, "Escape": 53]
let besides: [String: CGEventFlags] = ["cmd": .maskCommand, "shift": .maskShift]

func key(_ code: CGKeyCode, _ held: CGEventFlags = []) {
  for isDown in [true, false] {
    let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
    event?.flags = held
    event?.post(tap: .cghidEventTap)
    usleep(20_000)
  }
}

func writes(_ text: String) throws {
  for letter in text {
    let isShifted = letter.isUppercase || shifted[letter] != nil
    guard let code = keys[shifted[letter] ?? Character(letter.lowercased())] else {
      throw Never(what: "a key for a letter")
    }
    key(code, isShifted ? .maskShift : [])
  }
}

/// Keys by their names, each with what is held beside it: `cmd+q`.
func presses(_ keysNamed: [String]) throws {
  for named_ in keysNamed {
    var parts = named_.split(separator: "+").map(String.init)
    let last = parts.removeLast()
    guard let code = named[last] ?? keys[Character(last)] else { throw Never(what: "the key \(last)") }
    key(code, CGEventFlags(parts.compactMap { besides[$0] }))
  }
}

func presses(_ name: String, _ role: String, _ called: String) throws {
  // A field's name goes on with what stands in it, and so does one that is told with … at its end.
  let goesOn = ["entry", "password text"].contains(role) || called.hasSuffix("…")
  let begins = called.hasSuffix("…") ? String(called.dropLast()) : called
  let found = try until("the \(role) \"\(called)\" of \(name)") {
    things(name).first { $0.role == role && ($0.text == called || goesOn && $0.text.hasPrefix(begins)) }?.middle
  }
  press(found)
}

/// An entry of a menu of the app's, which is at the top of the screen and in no window.
func chooses(_ menu: String, _ entry: String) throws {
  func held(_ of: AXUIElement?, _ called: String) -> AXUIElement? {
    let children: [AXUIElement] = of.flatMap { value($0, "AXChildren") } ?? []
    return children.first { value($0, "AXTitle") == called }
  }
  func opened() -> AXUIElement? {
    held(app().first.flatMap { value(AXUIElementCreateApplication($0), "AXMenuBar") }, menu)
  }
  press(try until("the menu \"\(menu)\"") { opened().flatMap(frame).map { CGPoint(x: $0.midX, y: $0.midY) } })
  let found = try until("\"\(entry)\" in the menu \"\(menu)\"") {
    let its: [AXUIElement] = opened().flatMap { value($0, "AXChildren") } ?? []
    return held(its.first, entry).flatMap(frame).map { CGPoint(x: $0.midX, y: $0.midY) }
  }
  press(found)
}

// ── the screen, from outside ──────────────────────────────────

/// What a Mac's own screen is furnished with: none of it is anybody's window.
let furniture: Set = [
  "Control Center", "Dock", "Notification Center", "Spotlight", "SystemUIServer",
  "TextInputMenuAgent", "Window Server", "WindowManager", "Wallpaper",
]

func onScreen() -> [(number: Int, whose: String)] {
  let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
  return (listed as? [[String: Any]] ?? []).compactMap {
    guard let number = $0["kCGWindowNumber"] as? Int, let owner = $0["kCGWindowOwnerName"] as? String,
      !furniture.contains(owner)
    else { return nil }
    return (number, "\(owner): \($0["kCGWindowName"] as? String ?? "")")
  }
}

/// Whose the keyboard is, and the first window where the mouse is.
func before() -> [String: String] {
  let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
  let ours = app()
  func whose(_ window: [String: Any]?) -> String {
    guard let window, let owner = window["kCGWindowOwnerPID"] as? pid_t else { return "nobody: nothing" }
    return "\(ours.contains(owner) ? "prism" : window["kCGWindowOwnerName"] as? String ?? "?"): \(window["kCGWindowName"] as? String ?? "")"
  }
  let windows = listed.filter { !furniture.contains($0["kCGWindowOwnerName"] as? String ?? "") }
  let mouse = CGEvent(source: nil)?.location ?? .zero
  let under = windows.first {
    ($0["kCGWindowBounds"] as! CFDictionary?).flatMap(CGRect.init(dictionaryRepresentation:))?.contains(mouse) ?? false
  }
  var keyboard: pid_t = 0
  if let focused: AXUIElement = value(AXUIElementCreateSystemWide(), "AXFocusedApplication") { AXUIElementGetPid(focused, &keyboard) }
  let front = windows.first { $0["kCGWindowOwnerPID"] as? pid_t == keyboard }
  let name = NSRunningApplication(processIdentifier: keyboard)?.localizedName ?? "nobody"
  return ["front": front.map(whose) ?? "\(ours.contains(keyboard) ? "prism" : name): no window", "under": whose(under)]
}

/// Every window that came to be there, however short.
final class Watch: Sendable {
  private let came = OSAllocatedUnfairLock(initialState: (numbers: Set<Int>(), names: [String]()))
  init() {
    Thread.detachNewThread { [came] in
      while true {
        for (number, whose) in onScreen() {
          came.withLock { if $0.numbers.insert(number).inserted { $0.names.append(whose) } }
        }
        // A menu that is ended as it opens is there for less than a picture of the screen.
        usleep(5_000)
      }
    }
  }
  var names: [String] { came.withLock { $0.names } }
}

func isLocked() -> Bool {
  let said = CGSessionCopyCurrentDictionary() as? [String: Any]
  return said?["CGSSessionScreenIsLocked"] as? Bool ?? false
}

/// A function of the system's that no header of its names.
func hidden<F>(_ library: String?, _ name: String, _ kind: F.Type) throws -> F {
  guard let found = dlsym(dlopen(library, RTLD_NOW), name) else { throw Never(what: name) }
  return unsafeBitCast(found, to: kind)
}

/// The app's pages' processes that no sandbox of the system's holds, and that there is one at all.
func unheld() throws -> [String] {
  let answers = try hidden(nil, "responsibility_get_pid_responsible_for_pid", (@convention(c) (pid_t) -> pid_t).self)
  let checks = try hidden(nil, "sandbox_check", (@convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32).self)
  var all = [pid_t](repeating: 0, count: 8192)
  let many = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size))
  let app = programs("prism")
  var path = [CChar](repeating: 0, count: 4096)
  return all.prefix(Int(max(many, 0))).filter {
    proc_pidpath($0, &path, UInt32(path.count)) > 0
      && String(cString: path).hasSuffix("/com.apple.WebKit.WebContent") && app.contains(answers($0))
  }.map { checks($0, nil, 0) == 0 ? "the system's sandbox" : "" }
}

// ── one thing after another ───────────────────────────────────

let watch = Watch()

func does(_ what: String, _ rest: [String]) throws -> Any {
  switch what {
  case "shows": return shows(rest[0])
  case "sees":
    _ = try until("\"\(rest[1])\" in \(rest[0])") { things(rest[0]).contains { $0.text.contains(rest[1]) } ? true : nil }
  case "presses": try presses(rest[0], rest[1], rest[2])
  case "types" where rest[0] == "a file's text":
    try writes(String(contentsOfFile: rest[1], encoding: .utf8))
    usleep(300_000)
    key(36)
  case "types":
    try presses(rest[0], rest[1], rest[2])
    try writes(rest[3])
  case "measures":
    let box = try until("the \(rest[1]) \"\(rest[2])\" of \(rest[0])") { things(rest[0]).first { $0.role == rest[1] && $0.text == rest[2] }?.box }
    return [box.minX, box.minY, box.width, box.height]
  case "scrolls":
    let at = try until("a dialog of \(rest[0])") { things(rest[0]).first { $0.role == "dialog" }?.middle }
    mouse(.mouseMoved, at)
    for _ in 0..<20 {
      CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: -5, wheel2: 0, wheel3: 0)?
        .post(tap: .cghidEventTap)
      usleep(20_000)
    }
  case "chooses": try chooses(rest[0], rest[1])
  case "writes": try writes(rest[0])
  case "keys": try presses(rest)
  case "goes": programs(rest[0]).first.flatMap(NSRunningApplication.init(processIdentifier:))?.activate()
  case "windows": return watch.names
  case "trace": return traces()
  case "before": return before()
  case "screen": return onScreen().map(\.whose)
  case "locked": return isLocked()
  case "locks":
    let library = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
    _ = try hidden(library, "SACLockScreenImmediate", (@convention(c) () -> Int32).self)()
  case "unheld": return try unheld()
  default: throw Never(what: "a hand that \(what)")
  }
  return NSNull()
}

setbuf(stdout, nil)
while let line = readLine() {
  let asked = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String] ?? []
  let answer: [String: Any]
  do { answer = ["did": try does(asked.first ?? "", Array(asked.dropFirst()))] } catch let never as Never { answer = ["never": never.what] }
  print(String(decoding: try JSONSerialization.data(withJSONObject: answer), as: UTF8.self))
}
