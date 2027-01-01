// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit
import AuthenticationServices

// A page that the Mac's person signs in on, in a browser of their own, and the
// link it sends them back by. The system hands that link to this program and to
// no other, whoever else claims its scheme, and says so where they closed the
// page.

/// As `macos/session.rs` reads it.
private enum Answer: Int32 {
  case back, cancelled, unavailable
}

/// The pages that are open, each by its prompt's number.
@MainActor private var pages: [UInt64: ASWebAuthenticationSession] = [:]
@MainActor private let anchor = Anchor()

/// Which window the browser's own question belongs to.
private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    frontWindow()
  }
}

/// The window that a window of the system's belongs to.
@MainActor func frontWindow() -> NSWindow {
  NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first { $0.isVisible }
    ?? NSWindow()
}

private func text(_ start: UnsafeRawPointer, _ length: Int) -> String {
  String(decoding: UnsafeRawBufferPointer(start: start, count: length), as: UTF8.self)
}

/// Opens the page at `page` as the prompt `number`, and waits for a link of
/// `scheme`. `answered` is told what came of it, and the link where there is
/// one.
@_cdecl("prism_session_ask")
func sessionAsk(
  _ number: UInt64, _ page: UnsafeRawPointer, _ pageLength: Int,
  _ scheme: UnsafeRawPointer, _ schemeLength: Int,
  _ answered: @escaping Answered
) {
  let (page, scheme) = (text(page, pageLength), text(scheme, schemeLength))
  let ended: @Sendable (URL?, Error?) -> Void = { back, error in
    guard isAnswered(number) else { return }
    DispatchQueue.main.async {
      pages[number] = nil
      guard let back else {
        let isCancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
        if !isCancelled {
          let why = (error as NSError?).map { "\($0.domain) \($0.code)" } ?? "no reason"
          log.error("The browser opened no page: \(why, privacy: .public)")
        }
        return answered(number, (isCancelled ? Answer.cancelled : .unavailable).rawValue, nil, 0)
      }
      NSApplication.shared.activate()
      let link = Array(back.absoluteString.utf8)
      answered(number, Answer.back.rawValue, link, link.count)
    }
  }
  puttingUp(number) { DispatchQueue.main.async { pages.removeValue(forKey: number)?.cancel() } }
  DispatchQueue.main.async {
    guard isUp(number) else { return }
    guard let url = URL(string: page) else { return ended(nil, nil) }
    let session = ASWebAuthenticationSession(
      url: url, callbackURLScheme: scheme, completionHandler: ended)
    session.presentationContextProvider = anchor
    pages[number] = session
    if !session.start() { ended(nil, nil) }
  }
}
