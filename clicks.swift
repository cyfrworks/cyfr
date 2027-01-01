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
func click(_ at: CGPoint, state: Int64, tap: CGEventTapLocation) {
  let source = CGEventSource(stateID: .hidSystemState)
  for (kind, wait) in [(CGEventType.mouseMoved, 160_000), (.leftMouseDown, 60_000), (.leftMouseUp, 60_000)] as [(CGEventType, UInt32)] {
    let e = CGEvent(mouseEventSource: source, mouseType: kind, mouseCursorPosition: at, mouseButton: .left)
    if kind != .mouseMoved { e?.setIntegerValueField(.mouseEventClickState, value: state) }
    e?.post(tap: tap); usleep(wait)
  }
}
func key(_ code: CGKeyCode) { for down in [true, false] { let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down); e?.flags = .maskCommand; e?.post(tap: .cghidEventTap); usleep(30_000) } }
let others: [(String, () -> Void)] = [
  ("TextEdit with its window", { sh("echo one > /tmp/one.txt; open -a TextEdit /tmp/one.txt"); sleep(3) }),
  ("TextEdit, its window closed", { sh("echo one > /tmp/one.txt; open -a TextEdit /tmp/one.txt"); sleep(3); key(13); sleep(2) }),
  ("Finder without a window", { sh("osascript -e 'tell application \"Finder\" to close every window' 2>/dev/null; open -a Finder"); sleep(2); key(13); sleep(2) }),
]
for round in 1...2 {
  for (who, prepares) in others {
    for (state, tap, called) in [(0, .cghidEventTap, "as the hand does"), (1, .cghidEventTap, "said to be a first click"), (1, .cgSessionEventTap, "the same, at the session")] as [(Int64, CGEventTapLocation, String)] {
      sh("pkill -x TextEdit; pkill -x Calculator; sleep 1; open -a Calculator; sleep 3")
      prepares()
      guard let its = box("Calculator") else { print("\(round) \(who): no Calculator"); continue }
      let before = front()
      // The bar over its keys: it presses none.
      let at = CGPoint(x: its.midX, y: its.minY + 14)
      click(at, state: state, tap: tap); usleep(900_000)
      let one = front(); click(at, state: state, tap: tap); usleep(900_000)
      print("\(round) \(who) | \(called) | before: \(before) | after one: \(one) | after two: \(front())"); fflush(stdout)
    }
  }
}
