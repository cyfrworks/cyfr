// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit
import UserNotifications
import os

// The Mac's own notices, and the number at the program's icon in the Dock. What
// either says is the host's. The Mac asks its person once whether CYFR may give
// any, as the first is due. Until they say yes it gives none, and shows no number
// either.

/// Who is told that the notice of a place was pressed.
typealias NoticePressed = @Sendable @convention(c) (UInt64) -> Void

/// The Mac knows a program by its package, and ends one that has none and asks
/// for this.
private let isPackaged = Bundle.main.bundleURL.pathExtension == "app"

/// The places of the notices that are to stand. One may be taken back before its
/// person has said whether there may be any.
private let standing = OSAllocatedUnfairLock<Set<UInt64>>(initialState: [])

private final class Presses: NSObject, UNUserNotificationCenterDelegate {
  private let pressed: NoticePressed

  init(_ pressed: @escaping NoticePressed) {
    self.pressed = pressed
  }

  /// The host gives none that its person need not see, whatever is in front.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notice: UNNotification,
    withCompletionHandler shows: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    shows([.banner, .list])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler done: @escaping () -> Void
  ) {
    if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      let place = UInt64(response.notification.request.identifier)
    {
      pressed(place)
    }
    done()
  }
}

/// The Mac holds on to nobody that it tells.
@MainActor private var presses: Presses?

/// Has `pressed` told of each press from now on. What a program before this one
/// gave leads nowhere, and goes. It is called on the main thread.
@_cdecl("prism_notices_hear")
func noticesHear(_ pressed: @escaping NoticePressed) {
  guard isPackaged else { return }
  MainActor.assumeIsolated {
    let hears = Presses(pressed)
    presses = hears
    let center = UNUserNotificationCenter.current()
    center.delegate = hears
    center.removeAllDeliveredNotifications()
  }
}

private func text(_ start: UnsafeRawPointer, _ length: Int) -> String {
  String(decoding: UnsafeRawBufferPointer(start: start, count: length), as: UTF8.self)
}

/// Gives the notice of `place`, in the place of the one before that had it.
@_cdecl("prism_notice_give")
func noticeGive(
  _ place: UInt64,
  _ title: UnsafeRawPointer, _ titleLength: Int,
  _ says: UnsafeRawPointer, _ saysLength: Int
) {
  guard isPackaged else { return }
  let (title, says) = (text(title, titleLength), text(says, saysLength))
  standing.withLock { _ = $0.insert(place) }
  // With the number: else the Mac's own list of what CYFR may has no such line.
  let asks: UNAuthorizationOptions = [.alert, .badge]
  UNUserNotificationCenter.current().requestAuthorization(options: asks) { may, why in
    guard may else {
      let why = (why as NSError?).map { "\($0.domain) \($0.code)" } ?? "its person said no"
      return log.info("No notice may be given: \(why, privacy: .public)")
    }
    DispatchQueue.main.async { showCount() }
    guard standing.withLock({ $0.contains(place) }) else { return }
    let content = UNMutableNotificationContent()
    (content.title, content.body) = (title, says)
    let notice = UNNotificationRequest(identifier: "\(place)", content: content, trigger: nil)
    UNUserNotificationCenter.current().add(notice)
  }
}

@_cdecl("prism_notice_take_back")
func noticeTakeBack(_ place: UInt64) {
  guard isPackaged, standing.withLock({ $0.remove(place) }) != nil else { return }
  let center = UNUserNotificationCenter.current()
  center.removePendingNotificationRequests(withIdentifiers: ["\(place)"])
  center.removeDeliveredNotifications(withIdentifiers: ["\(place)"])
}

@_cdecl("prism_notices_clear")
func noticesClear() {
  guard isPackaged else { return }
  standing.withLock { $0 = [] }
  UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
  UNUserNotificationCenter.current().removeAllDeliveredNotifications()
}

@MainActor private var count: UInt64 = 0

/// What was said of the icon before its person said yes is said again after.
@MainActor private func showCount() {
  NSApplication.shared.dockTile.badgeLabel = nil
  if count > 0 { NSApplication.shared.dockTile.badgeLabel = "\(count)" }
}

/// Has the icon in the Dock say `waits`, and nothing where it is none. It is
/// called on the main thread.
@_cdecl("prism_icon_count")
func iconCount(_ waits: UInt64) {
  MainActor.assumeIsolated {
    count = waits
    showCount()
  }
}
