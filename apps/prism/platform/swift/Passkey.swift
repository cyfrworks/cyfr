// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit
import AuthenticationServices
import Security

// A passkey of the site this program was signed for, in the Mac's own window.
// What it signs is whatever is asked: whoever asks draws that up.

/// As `macos/passkey.rs` reads it.
private enum Answer: Int32 {
  case signed, closed, nothing
}

/// The Mac looks up whether the site names this program as it is first asked,
/// and says meanwhile that it could not verify that: it is asked again so often,
/// after so long.
private let lookups = 4
private let between = 1.0

private func text(_ start: UnsafeRawPointer, _ length: Int) -> String {
  String(decoding: UnsafeRawBufferPointer(start: start, count: length), as: UTF8.self)
}

private func data(_ start: UnsafeRawPointer, _ length: Int) -> Data {
  Data(UnsafeRawBufferPointer(start: start, count: length))
}

/// Whether this program was signed to have the passkeys of `site`.
@_cdecl("prism_passkey_is_given")
func passkeyIsGiven(_ site: UnsafeRawPointer, _ length: Int) -> Bool {
  guard let own = SecTaskCreateFromSelf(nil) else { return false }
  let name = "com.apple.developer.associated-domains" as CFString
  let given = SecTaskCopyValueForEntitlement(own, name, nil) as? [String]
  return given?.contains("webcredentials:\(text(site, length))") ?? false
}

/// Stands in for the delegate of the window that asks, for as long as the Mac's
/// own is open on it, to have that begin `room` points under its title: over that
/// stands what it is for. Whatever else the window tells goes to the one before.
@MainActor
private final class Places: NSObject, NSWindowDelegate {
  /// AppKit asks a delegate on the main thread alone, by methods that do not say so.
  private struct Before: @unchecked Sendable { let it: (any NSWindowDelegate)? }

  private let window: NSWindow
  private let room: CGFloat
  private nonisolated let before: Before

  init(_ window: NSWindow, _ room: CGFloat) {
    (self.window, self.room, before) = (window, room, Before(it: window.delegate))
    super.init()
    window.delegate = self
  }

  func ends() {
    if window.delegate === self { window.delegate = before.it }
  }

  func window(_ window: NSWindow, willPositionSheet sheet: NSWindow, using rect: NSRect) -> NSRect {
    NSRect(x: rect.minX, y: rect.minY - room, width: rect.width, height: rect.height)
  }

  nonisolated override func responds(to asked: Selector!) -> Bool {
    super.responds(to: asked) || before.it?.responds(to: asked) ?? false
  }

  nonisolated override func forwardingTarget(for asked: Selector!) -> Any? { before.it }
}

/// One question, until it is answered or taken away.
@MainActor
private final class Question: NSObject, ASAuthorizationControllerDelegate,
  ASAuthorizationControllerPresentationContextProviding
{
  static var open: [UInt64: Question] = [:]

  let number: UInt64
  let request: ASAuthorizationPlatformPublicKeyCredentialAssertionRequest
  let answered: Answered
  let window = askingWindow()
  let places: Places
  var controller: ASAuthorizationController?
  var tries = 0
  /// Whether the Mac's window was there, which is a sheet of this program's own.
  var wasShown = false

  init(
    _ number: UInt64, _ request: ASAuthorizationPlatformPublicKeyCredentialAssertionRequest,
    _ room: CGFloat, _ answered: @escaping Answered
  ) {
    (self.number, self.request, self.answered) = (number, request, answered)
    places = Places(window, room)
    super.init()
    NotificationCenter.default.addObserver(
      self, selector: #selector(shows), name: NSWindow.willBeginSheetNotification, object: window)
  }

  @objc func shows() { wasShown = true }

  func asks() {
    guard isUp(number) else { return }
    let controller = ASAuthorizationController(authorizationRequests: [request])
    controller.delegate = self
    controller.presentationContextProvider = self
    (self.controller, tries) = (controller, tries + 1)
    // What the Mac has not at hand it says at once, and asks for no telephone:
    // the browser does that.
    controller.performRequests(options: .preferImmediatelyAvailableCredentials)
  }

  /// It is open no more, by whichever way.
  static func forget(_ number: UInt64) -> Question? {
    let question = open.removeValue(forKey: number)
    question?.places.ends()
    return question
  }

  func ends(_ answer: Answer, _ with: Data = Data()) {
    _ = Question.forget(number)
    guard isAnswered(number) else { return }
    with.withUnsafeBytes { answered(number, answer.rawValue, $0.baseAddress, $0.count) }
  }

  func presentationAnchor(for _: ASAuthorizationController) -> ASPresentationAnchor {
    window
  }

  func authorizationController(
    controller: ASAuthorizationController,
    didCompleteWithAuthorization authorization: ASAuthorization
  ) {
    guard controller === self.controller else { return }
    guard
      let given = authorization.credential
        as? ASAuthorizationPlatformPublicKeyCredentialAssertion
    else { return ends(.nothing) }
    let parts: [Data?] = [
      given.credentialID, given.userID, given.rawAuthenticatorData, given.rawClientDataJSON,
      given.signature,
    ]
    var all = Data()
    for part in parts.map({ $0 ?? Data() }) {
      withUnsafeBytes(of: UInt32(part.count).bigEndian) { all.append(contentsOf: $0) }
      all.append(part)
    }
    ends(.signed, all)
  }

  func authorizationController(
    controller: ASAuthorizationController, didCompleteWithError error: any Error
  ) {
    guard controller === self.controller else { return }
    let (why, code) = (error as NSError, (error as? ASAuthorizationError)?.code)
    if code == .failed, !wasShown, tries < lookups {
      DispatchQueue.main.asyncAfter(deadline: .now() + between) { self.asks() }
      return
    }
    // The Mac has one number for having none to give and for its person closing
    // the window, and says a reason for the first alone. Where neither that nor a
    // window was seen, its person stays where they are and chooses: a browser that
    // nobody asked for is worse.
    let isClosed = wasShown || code == .canceled && why.localizedFailureReason == nil
    if !isClosed {
      log.info("The Mac gave no passkey: \(why.domain, privacy: .public) \(why.code)")
    }
    ends(isClosed ? .closed : .nothing)
  }
}

/// Asks for a passkey of `site` over `challenge` as the prompt `number`: the one
/// whose name is `by`, or whichever the person picks where that has no bytes. The
/// Mac's window begins `room` points under the title of the one that asks.
/// `answered` is told what came of it, and with a signature its parts.
@_cdecl("prism_passkey_ask")
func passkeyAsk(
  _ number: UInt64, _ site: UnsafeRawPointer, _ siteLength: Int,
  _ challenge: UnsafeRawPointer, _ challengeLength: Int,
  _ by: UnsafeRawPointer, _ byLength: Int, _ room: UInt32, _ answered: @escaping Answered
) {
  let (site, challenge) = (text(site, siteLength), data(challenge, challengeLength))
  let by = data(by, byLength)
  puttingUp(number) {
    DispatchQueue.main.async { Question.forget(number)?.controller?.cancel() }
  }
  DispatchQueue.main.async {
    let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(
      relyingPartyIdentifier: site)
    let request = provider.createCredentialAssertionRequest(challenge: challenge)
    request.userVerificationPreference = .required
    if !by.isEmpty {
      request.allowedCredentials = [
        ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: by)
      ]
    }
    let question = Question(number, request, CGFloat(room), answered)
    Question.open[number] = question
    question.asks()
  }
}
