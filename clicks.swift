import AppKit
import ApplicationServices
// Which kind of click brings a program to the front, and when none does.
func sh(_ line: String) { let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", line]; try? p.run(); p.waitUntilExit() }
func front() -> String {
  var it: CFTypeRef?; var pid: pid_t = 0
  if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), "AXFocusedApplication" as CFString, &it) == .success { AXUIElementGetPid(it as! AXUIElement, &pid) }
  let p = Process(), out = Pipe(); p.executableURL = URL(fileURLWithPath: "/usr/bin/lsappinfo"); p.arguments = ["info", "-only", "name", "-app", String(decoding: { let q = Process(), o = Pipe(); q.executableURL = URL(fileURLWithPath: "/usr/bin/lsappinfo"); q.arguments = ["front"]; q.standardOutput = o; try? q.run(); let d = o.fileHandleForReading.readDataToEndOfFile(); q.waitUntilExit(); return d }(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)]; p.standardOutput = out; try? p.run(); let said = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines); p.waitUntilExit()
  return "keyboard \(pid == 0 ? "nobody" : NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"), front \(said)"
}
func box(_ name: String) -> CGRect? {
  let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
  return all.first { $0["kCGWindowOwnerName"] as? String == name && $0["kCGWindowLayer"] as? Int == 0 }.flatMap { CGRect(dictionaryRepresentation: $0["kCGWindowBounds"] as! CFDictionary) }
}
/// A point of Calculator's window that no other window lies over, off its keys where it can be.
func free() -> CGPoint? {
  let all = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []).filter { $0["kCGWindowLayer"] as? Int == 0 }
  guard let its = box("Calculator") else { return nil }
  for y in [14.0, 40, 70, Double(its.height) - 8] { for x in stride(from: 90.0, to: Double(its.width) - 4, by: 12) {
    let at = CGPoint(x: its.minX + x, y: its.minY + y)
    let top = all.first { CGRect(dictionaryRepresentation: $0["kCGWindowBounds"] as! CFDictionary)!.contains(at) }
    if top?["kCGWindowOwnerName"] as? String == "Calculator" { return at }
  } }
  return nil
}
func click(_ at: CGPoint, state: Int64, tap: CGEventTapLocation) {
  let source = CGEventSource(stateID: .hidSystemState)
  for (kind, wait) in [(CGEventType.mouseMoved, 160_000), (.leftMouseDown, 60_000), (.leftMouseUp, 60_000)] as [(CGEventType, UInt32)] {
    let e = CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: at, mouseButton: .left)
    if kind != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: state) }
    e?.post(tap: tap); usleep(wait)
  }
}
func key(_ code: CGKeyCode) { for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down); e?.flags = .maskCommand; e?.post(tap: .cghidEventTap); usleep(30_000) } }
func calls(_ name: String) -> String { String(name.split(separator: "\"").last ?? "?") }
let closes = { key(13); sleep(2) }
let cases: [(String, () -> Void)] = [
  ("TextEdit with a window", { sh("open -a Calculator; sleep 2; open -a TextEdit /tmp/one.txt; sleep 3") }),
  ("TextEdit without", { sh("open -a Calculator; sleep 2; open -a TextEdit /tmp/one.txt; sleep 3"); closes() }),
  ("Finder with a window", { sh("open -a Calculator; sleep 2; open /tmp; sleep 3") }),
  ("Finder without", { sh("open -a Calculator; sleep 2; open /tmp; sleep 3"); closes() }),
  ("Finder with a window, Calculator begun by -g", { sh("open /tmp; sleep 2; open -g -a Calculator; sleep 4") }),
  ("Finder without, Calculator begun by -g", { sh("open /tmp; sleep 2"); closes(); sh("open -g -a Calculator; sleep 4") }),
]
sh("echo one > /tmp/one.txt")
for round in 1...2 {
  for (who, prepares) in cases {
    sh("pkill -x TextEdit; pkill -x Calculator; osascript -e 'tell application \"Finder\" to close every window' >/dev/null 2>&1; sleep 1")
    prepares()
    guard let at = free() else { print("\(round) \(who): no place on Calculator"); continue }
    let before = front(); var after: [String] = []
    for _ in 1...3 { click(at, state: 1, tap: .cghidEventTap); usleep(900_000); after.append(calls(front())) }
    print("\(round) \(who) | before: \(calls(before)) | after each click: \(after.joined(separator: ", "))"); fflush(stdout)
  }
}
