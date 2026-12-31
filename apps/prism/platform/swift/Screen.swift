// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit
import os

// The person's session at the screen: whether it is locked, whether it is the
// one that is shown, and whether the Mac sleeps.

/// As `macos/screen.rs` reads it.
private enum State: Int32 {
  case unknown, unlocked, locked, suspended
}

private struct Noticed {
  var isLocked = false
  var isAsleep = false
}

/// What the notices said last.
private let noticed = OSAllocatedUnfairLock(initialState: Noticed())

/// How it stands now. The window server is asked each time. That the screen is
/// locked goes by its word and by the notice of it, whichever says so.
@_cdecl("prism_screen_state")
func screenState() -> Int32 {
  let last = noticed.withLock { $0 }
  let session = CGSessionCopyCurrentDictionary() as? [String: Any]
  let state: State =
    if last.isAsleep {
      .suspended
    } else if let session, let isShown = session[kCGSessionOnConsoleKey] as? Bool {
      isShown && !last.isLocked && session["CGSSessionScreenIsLocked"] as? Bool != true
        ? .unlocked : .locked
    } else {
      .unknown
    }
  return state.rawValue
}

private final class Watch: NSObject, Sendable {
  let changed: @convention(c) () -> Void

  init(_ changed: @escaping @convention(c) () -> Void) {
    self.changed = changed
  }

  private func note(_ change: @Sendable (inout Noticed) -> Void) {
    noticed.withLock(change)
    changed()
  }

  @objc func locked() { note { $0.isLocked = true } }
  @objc func unlocked() { note { $0.isLocked = false } }
  @objc func sleeps() { note { $0.isAsleep = true } }
  @objc func woke() { note { $0.isAsleep = false } }
  @objc func switched() { changed() }
}

/// Kept for as long as the program runs: a center does not keep whom it tells.
private let watch = OSAllocatedUnfairLock<Watch?>(initialState: nil)

/// Has `changed` called whenever the state may be another, on the main thread.
/// It is asked for once.
@_cdecl("prism_screen_watch")
func screenWatch(_ changed: @escaping @convention(c) () -> Void) {
  let told = Watch(changed)
  watch.withLock { $0 = told }
  // A program that is not in front is told of these later, unless it says
  // otherwise.
  let everywhere = DistributedNotificationCenter.default()
  for (name, selector) in [
    ("com.apple.screenIsLocked", #selector(Watch.locked)),
    ("com.apple.screenIsUnlocked", #selector(Watch.unlocked)),
  ] {
    everywhere.addObserver(
      told, selector: selector, name: Notification.Name(name), object: nil,
      suspensionBehavior: .deliverImmediately)
  }
  let workspace = NSWorkspace.shared.notificationCenter
  for (name, selector) in [
    (NSWorkspace.willSleepNotification, #selector(Watch.sleeps)),
    (NSWorkspace.didWakeNotification, #selector(Watch.woke)),
    (NSWorkspace.sessionDidResignActiveNotification, #selector(Watch.switched)),
    (NSWorkspace.sessionDidBecomeActiveNotification, #selector(Watch.switched)),
  ] {
    workspace.addObserver(told, selector: selector, name: name, object: nil)
  }
}
