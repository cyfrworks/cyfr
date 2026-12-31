// Reads what a program tells assistive programs, and presses: a first try at the Mac's hand.
import AppKit
import ApplicationServices
setbuf(stdout, nil)
func value(_ of: AXUIElement, _ name: String) -> Any? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(of, name as CFString, &v) == .success ? v : nil }
func walk(_ it: AXUIElement, _ depth: Int, _ left: inout Int) {
  if depth > 30 || left <= 0 { return }
  left -= 1
  let role = value(it, "AXRole") as? String ?? "?"
  let words = ["AXTitle", "AXDescription", "AXValue"].compactMap { value(it, $0) as? String }.filter { !$0.isEmpty }
  if role == "AXMenuBar" { return }
  if !words.isEmpty { print(String(repeating: " ", count: depth) + role + ": " + words.joined(separator: " / ").prefix(120)) }
  for child in value(it, "AXChildren") as? [AXUIElement] ?? [] { walk(child, depth + 1, &left) }
}
func post(_ kind: CGEventType, _ at: CGPoint) { CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: .left)?.post(tap: .cghidEventTap) }
func find(_ it: AXUIElement, _ name: String, _ depth: Int = 0) -> AXUIElement? {
  if depth > 40 { return nil }
  let role = value(it, "AXRole") as? String ?? ""
  if role == "AXButton", ["AXTitle", "AXDescription"].contains(where: { value(it, $0) as? String == name }) { return it }
  if role == "AXMenuBar" { return nil }
  for child in value(it, "AXChildren") as? [AXUIElement] ?? [] { if let found = find(child, name, depth + 1) { return found } }
  return nil
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "press" {
  var seen = Set<pid_t>()
  for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? [] {
    guard let pid = w["kCGWindowOwnerPID"] as? pid_t, seen.insert(pid).inserted, let button = find(AXUIElementCreateApplication(pid), CommandLine.arguments[2]) else { continue }
    var at = CGPoint.zero, size = CGSize.zero
    AXValueGetValue(value(button, "AXPosition") as! AXValue, .cgPoint, &at); AXValueGetValue(value(button, "AXSize") as! AXValue, .cgSize, &size)
    let middle = CGPoint(x: at.x + size.width / 2, y: at.y + size.height / 2)
    post(.mouseMoved, middle); usleep(100_000); post(.leftMouseDown, middle); usleep(50_000); post(.leftMouseUp, middle); usleep(100_000)
    print("pressed", CommandLine.arguments[2], "of", w["kCGWindowOwnerName"] ?? "", middle); exit(0)
  }
  print("no such button"); exit(1)
}
/// The key of each letter on an American keyboard.
let keys: [Character: CGKeyCode] = ["a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50, " ": 49]
let shifted: [Character: Character] = ["!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "|": "\\", "~": "`"]
let source = CGEventSource(stateID: .hidSystemState)
func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
  for down in [true, false] { let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)!; e.flags = flags; e.post(tap: .cghidEventTap); usleep(25000) }
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "type" {
  // What the file holds, key by key, and Return.
  for letter in try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8) {
    let base = shifted[letter] ?? Character(letter.lowercased()), isShifted = shifted[letter] != nil || letter.isUppercase
    guard let code = keys[base] else { print("a letter with no key"); exit(1) }
    if isShifted { CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: true)!.post(tap: .cghidEventTap); usleep(20000) }
    key(code, isShifted ? .maskShift : [])
    if isShifted { let up = CGEvent(keyboardEventSource: source, virtualKey: 56, keyDown: false)!; up.flags = []; up.post(tap: .cghidEventTap); usleep(20000) }
  }
  usleep(300000); key(36); exit(0)
}
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "at" {
  let at = CGPoint(x: Double(CommandLine.arguments[2])!, y: Double(CommandLine.arguments[3])!)
  post(.mouseMoved, at); usleep(100_000); post(.leftMouseDown, at); usleep(50_000); post(.leftMouseUp, at); usleep(100_000); exit(0)
}
if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "clear" { key(0, .maskCommand); key(51); exit(0) }
print("trusted:", AXIsProcessTrusted(), "screen:", CGPreflightScreenCaptureAccess(), "post:", CGPreflightPostEventAccess())
for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? [] { print("window:", w["kCGWindowOwnerName"] ?? "", "|", w["kCGWindowName"] ?? "", "layer", w["kCGWindowLayer"] ?? "") }
for app in NSWorkspace.shared.runningApplications where CommandLine.arguments.dropFirst().contains(where: { app.localizedName?.contains($0) == true }) {
  print("== \(app.localizedName ?? "") \(app.processIdentifier)")
  let element = AXUIElementCreateApplication(app.processIdentifier)
  AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
  var left = 200
  walk(element, 0, &left)
}
let s = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
print("session: locked", s["CGSSessionScreenIsLocked"] ?? "no", "console", s[kCGSessionOnConsoleKey as String] ?? "?")
