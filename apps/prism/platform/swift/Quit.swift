// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit

// Whoever quits the program from outside of its windows: in the Dock, in the list
// that Command and Tab show, or by another program. macOS sends one event for each
// of them, and the same as its person's session ends. AppKit answers it by ending
// the program at once.

/// A name as Apple events have them, of four letters.
private func named(_ name: StaticString) -> FourCharCode {
  name.withUTF8Buffer { $0.reduce(0) { $0 << 8 | FourCharCode($1) } }
}

/// What that event may say: why.
private let reason: AEKeyword = named("why?")

/// Of those reasons the ones by which the session ends: a log-out, a restart and a
/// shutdown, each as the Mac asks about it and as it is done. It stays where somebody
/// quits all there is.
private let ending: Set<FourCharCode> = [
  named("logo"), named("rlgo"), named("rrst"), named("rest"), named("rsdn"), named("shut"),
]

/// Whether `event` says that the session ends. Apple does not say in which of its
/// two parts the reason stands, or as which of the two kinds of a name.
private func endsSession(_ event: NSAppleEventDescriptor) -> Bool {
  let why = event.attributeDescriptor(forKeyword: reason) ?? event.paramDescriptor(forKeyword: reason)
  return why.map { ending.contains($0.enumCodeValue) || ending.contains($0.typeCodeValue) } ?? false
}

@MainActor private final class Quits: NSObject {
  let ends: @Sendable @convention(c) () -> Bool

  init(_ ends: @escaping @Sendable @convention(c) () -> Bool) {
    self.ends = ends
  }

  @objc func came(_ event: NSAppleEventDescriptor, replies: NSAppleEventDescriptor) {
    if endsSession(event) {
      NSApplication.shared.terminate(nil)
    } else if !ends() {
      // Another program that asked is told that this one goes on.
      let canceled = NSAppleEventDescriptor(int32: Int32(userCanceledErr))
      replies.setParam(canceled, forKeyword: AEKeyword(keyErrorNumber))
    }
  }
}

/// Who answers it, whom the system does not keep.
@MainActor private var answers: Quits?

/// Has `ends` called each time that somebody quits the program from outside of its
/// windows, which says whether it ends by that. It is called on the main thread once
/// the program has started, and so is `ends`.
@_cdecl("prism_program_quits")
func programQuits(_ ends: @escaping @Sendable @convention(c) () -> Bool) {
  MainActor.assumeIsolated {
    let quits = Quits(ends)
    answers = quits
    NSAppleEventManager.shared().setEventHandler(
      quits, andSelector: #selector(Quits.came(_:replies:)),
      forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
  }
}
