// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// A program that answers a quit by what the app does (`platform/swift/Quit.swift`),
// and sends itself one: for the reason it is given, which stands in the part of the
// event that it is told. It says whether it was asked, and whether it goes on. No
// other program may send one that has a reason, without the Mac asking its person.

let (given, part) = (CommandLine.arguments[1], CommandLine.arguments[2])
func code(_ name: String) -> FourCharCode { name.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }
setbuf(stdout, nil)

let program = NSApplication.shared
program.finishLaunching()
programQuits {
  print("asked")
  return false
}
let quit = NSAppleEventDescriptor(
  eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
  targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
  transactionID: AETransactionID(kAnyTransactionID))
if !given.isEmpty {
  let said = NSAppleEventDescriptor(enumCode: code(given))
  if part == "attribute" {
    quit.setAttribute(said, forKeyword: code("why?"))
  } else {
    quit.setParam(said, forKeyword: code("why?"))
  }
}
_ = try quit.sendEvent(options: [.waitForReply], timeout: 5)
print("goes on")
