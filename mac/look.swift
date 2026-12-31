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
  if !words.isEmpty { print(String(repeating: " ", count: depth) + role + ": " + words.joined(separator: " / ").prefix(120)) }
  for child in value(it, "AXChildren") as? [AXUIElement] ?? [] { walk(child, depth + 1, &left) }
}
print("trusted:", AXIsProcessTrusted(), "screen:", CGPreflightScreenCaptureAccess(), "post:", CGPreflightPostEventAccess())
for app in NSWorkspace.shared.runningApplications where CommandLine.arguments.dropFirst().contains(where: { app.localizedName?.contains($0) == true }) {
  print("== \(app.localizedName ?? "") \(app.processIdentifier)")
  let element = AXUIElementCreateApplication(app.processIdentifier)
  AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
  var left = 200
  walk(element, 0, &left)
}
for w in CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? [] { print("window:", w["kCGWindowOwnerName"] ?? "", "|", w["kCGWindowName"] ?? "", "layer", w["kCGWindowLayer"] ?? "") }
let s = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
print("session: locked", s["CGSSessionScreenIsLocked"] ?? "no", "console", s[kCGSessionOnConsoleKey as String] ?? "?")
