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
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "type" {
  // What the file holds, letter by letter, and Return.
  for unit in Array((try! String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)).utf16) {
    for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!; e.keyboardSetUnicodeString(stringLength: 1, unicodeString: [unit]); e.post(tap: .cghidEventTap); usleep(15000) }
  }
  for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down)!.post(tap: .cghidEventTap); usleep(15000) }
  exit(0)
}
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
