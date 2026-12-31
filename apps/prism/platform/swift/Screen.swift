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

/// What the window server cannot be asked, as the notices said it last.
private struct Noticed {
  /// The screen was locked, and the window server did not say so.
  var isLocked = false
  /// Until when the Mac counts as asleep, by the time that it has run.
  var asleepUntil: UInt64 = 0
}

private let noticed = OSAllocatedUnfairLock(initialState: Noticed())

/// How long the Mac has run, in nanoseconds. It stands still in a sleep.
private func hasRun() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

/// How long after a wake the Mac still counts as asleep. Whether it asks its
/// person to sign in is not settled any sooner.
private let settlesIn: UInt64 = 2_000_000_000

/// When it is looked again after a notice, in seconds: what the notice was of
/// may not be so yet, or the window server may not have answered.
private let looksAgainAfter: [TimeInterval] = [0.5, 2.5, 5]

/// What the window server says of the session, or nothing.
private func session() -> (isShown: Bool, isLocked: Bool)? {
  guard let said = CGSessionCopyCurrentDictionary() as? [String: Any],
    let isShown = said[kCGSessionOnConsoleKey] as? Bool
  else { return nil }
  // It is there while the screen is locked, and not otherwise.
  let isLocked = said["CGSSessionScreenIsLocked"].map { $0 as? Bool != false } ?? false
  return (isShown, isLocked)
}

/// How it stands now. The window server is asked each time.
@_cdecl("prism_screen_state")
func screenState() -> Int32 {
  let last = noticed.withLock { $0 }
  let state: State =
    if hasRun() < last.asleepUntil {
      .suspended
    } else if let session = session() {
      session.isShown && !session.isLocked && !last.isLocked ? .unlocked : .locked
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
    looks()
    looksAgain()
  }

  func looksAgain() {
    for seconds in looksAgainAfter {
      perform(#selector(looks), with: nil, afterDelay: seconds, inModes: [.common])
    }
  }

  @objc func looks() { changed() }

  @objc func locked() {
    let isSaid = session()?.isLocked == true
    note { $0.isLocked = !isSaid }
  }

  // Any program of the person's can post this one, so it ends no sleep.
  @objc func unlocked() { note { $0.isLocked = false } }
  @objc func sleeps() { note { $0.asleepUntil = .max } }

  @objc func woke() {
    let settled = hasRun() + settlesIn
    note { $0.asleepUntil = min($0.asleepUntil, settled) }
  }

  @objc func switched() { note { _ in } }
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
    // Either says it, so that one that is lost leaves nothing asleep.
    (NSWorkspace.didWakeNotification, #selector(Watch.woke)),
    (NSWorkspace.screensDidWakeNotification, #selector(Watch.woke)),
    (NSWorkspace.sessionDidResignActiveNotification, #selector(Watch.switched)),
    (NSWorkspace.sessionDidBecomeActiveNotification, #selector(Watch.switched)),
  ] {
    workspace.addObserver(told, selector: selector, name: name, object: nil)
  }
  // What changed until here was told to nobody.
  told.looksAgain()
}
