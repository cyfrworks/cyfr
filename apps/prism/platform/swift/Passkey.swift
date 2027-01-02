// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import AppKit
import AuthenticationServices
import Security

// A passkey of the site this program was signed for, one that there is or a new
// one, in the Mac's own window. What it signs is whatever is asked: whoever asks
// draws that up.

/// As `macos/passkey.rs` reads it.
private enum Answer: Int32 {
  case given, closed, nothing, failed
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

/// One question, until it is answered or taken away.
@MainActor
private final class Question: NSObject, ASAuthorizationControllerDelegate,
  ASAuthorizationControllerPresentationContextProviding
{
  static var open: [UInt64: Question] = [:]

  let number: UInt64
  let request: ASAuthorizationRequest
  /// Whether one is made, which its person is never asked for twice.
  let isNew: Bool
  let options: ASAuthorizationController.RequestOptions
  let answered: Answered
  let window: NSWindow
  let places: Places
  var controller: ASAuthorizationController?
  var tries = 0
  /// Whether the Mac's window was there, which is a sheet of this program's own.
  var wasShown = false
  /// Whether the window that asks has had the keyboard all the while. None can have
  /// been before its person then that this did not see.
  var isAtIt = false

  init(
    _ number: UInt64, _ window: NSWindow, _ request: ASAuthorizationRequest,
    _ options: ASAuthorizationController.RequestOptions, _ room: CGFloat,
    _ answered: @escaping Answered
  ) {
    (self.number, self.window) = (number, window)
    (self.request, self.options, self.answered) = (request, options, answered)
    isNew = request is ASAuthorizationPlatformPublicKeyCredentialRegistrationRequest
    places = Places(window, room)
    super.init()
    NotificationCenter.default.addObserver(
      self, selector: #selector(shows), name: NSWindow.willBeginSheetNotification, object: window)
    NotificationCenter.default.addObserver(
      self, selector: #selector(goes), name: NSWindow.didResignKeyNotification, object: window)
    isAtIt = window.isKeyWindow
  }

  @objc func shows() { wasShown = true }
  @objc func goes() { isAtIt = false }

  func asks() {
    guard isUp(number) else { return }
    let controller = ASAuthorizationController(authorizationRequests: [request])
    controller.delegate = self
    controller.presentationContextProvider = self
    (self.controller, tries) = (controller, tries + 1)
    controller.performRequests(options: options)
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
    let parts: [Data?]
    switch authorization.credential {
    case let signed as ASAuthorizationPlatformPublicKeyCredentialAssertion:
      parts = [
        signed.credentialID, signed.userID, signed.rawAuthenticatorData, signed.rawClientDataJSON,
        signed.signature,
      ]
    case let new as ASAuthorizationPlatformPublicKeyCredentialRegistration:
      parts = [new.credentialID, new.rawAttestationObject, new.rawClientDataJSON]
    default:
      return ends(.failed)
    }
    var all = Data()
    for part in parts.map({ $0 ?? Data() }) {
      withUnsafeBytes(of: UInt32(part.count).bigEndian) { all.append(contentsOf: $0) }
      all.append(part)
    }
    ends(.given, all)
  }

  func authorizationController(
    controller: ASAuthorizationController, didCompleteWithError error: any Error
  ) {
    guard controller === self.controller else { return }
    let (why, code) = (error as NSError, (error as? ASAuthorizationError)?.code)
    if code == .failed, !wasShown, !isNew || isAtIt, tries < lookups {
      DispatchQueue.main.asyncAfter(deadline: .now() + between) { self.asks() }
      return
    }
    // The Mac has one number for having none to give and for its person closing
    // the window, and says a reason for the first alone. Where neither that nor a
    // window was seen, its person stays where they are and chooses: a browser that
    // nobody asked for is worse. Whatever has another number went wrong, also where
    // the window was there, and says nothing of whether there is one.
    let hadNone = !wasShown && why.localizedFailureReason != nil
    let answer: Answer = code != .canceled ? .failed : hadNone ? .nothing : .closed
    if answer != .closed {
      log.info("The Mac gave no passkey: \(why.domain, privacy: .public) \(why.code)")
    }
    ends(answer)
  }
}

/// Puts up the question that `draws` has of the passkeys of `site`, as the prompt
/// `number`. The Mac's window begins `room` points under the title of the one that
/// asks. `answered` is told what came of it, and with a passkey its parts.
private func puts(
  _ number: UInt64, _ site: String, _ options: ASAuthorizationController.RequestOptions,
  _ room: UInt32, _ answered: @escaping Answered,
  _ draws: @escaping @MainActor @Sendable (ASAuthorizationPlatformPublicKeyCredentialProvider) ->
    ASAuthorizationRequest
) {
  puttingUp(number) {
    DispatchQueue.main.async { Question.forget(number)?.controller?.cancel() }
  }
  DispatchQueue.main.async {
    guard isUp(number) else { return }
    // On one that is not to be seen nobody would see the Mac's either.
    guard let window = askingWindow(), window.isVisible else {
      log.info("The Mac was asked for no passkey: no window of the app's is to be seen")
      if isAnswered(number) { answered(number, Answer.failed.rawValue, nil, 0) }
      return
    }
    let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(
      relyingPartyIdentifier: site)
    let question = Question(number, window, draws(provider), options, CGFloat(room), answered)
    Question.open[number] = question
    question.asks()
  }
}

/// Asks for a signature over `challenge`: of the passkey whose name is `by`, or of
/// whichever the person picks where that has no bytes. What the Mac has not at hand
/// it says at once, and asks for no telephone, since the browser does that. With
/// `elsewhere` it asks for one.
@_cdecl("prism_passkey_ask")
func passkeyAsk(
  _ number: UInt64, _ site: UnsafeRawPointer, _ siteLength: Int,
  _ challenge: UnsafeRawPointer, _ challengeLength: Int,
  _ by: UnsafeRawPointer, _ byLength: Int, _ elsewhere: Bool, _ room: UInt32,
  _ answered: @escaping Answered
) {
  let (challenge, by) = (data(challenge, challengeLength), data(by, byLength))
  let options: ASAuthorizationController.RequestOptions =
    elsewhere ? [] : .preferImmediatelyAvailableCredentials
  puts(number, text(site, siteLength), options, room, answered) { provider in
    let request = provider.createCredentialAssertionRequest(challenge: challenge)
    request.userVerificationPreference = .required
    if !by.isEmpty {
      request.allowedCredentials = [
        ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: by)
      ]
    }
    return request
  }
}

/// Asks for a new one, which signs `challenge`, keeps `user` and goes by `name`.
@_cdecl("prism_passkey_make")
func passkeyMake(
  _ number: UInt64, _ site: UnsafeRawPointer, _ siteLength: Int,
  _ challenge: UnsafeRawPointer, _ challengeLength: Int,
  _ user: UnsafeRawPointer, _ userLength: Int, _ name: UnsafeRawPointer, _ nameLength: Int,
  _ room: UInt32, _ answered: @escaping Answered
) {
  let (challenge, user) = (data(challenge, challengeLength), data(user, userLength))
  let name = text(name, nameLength)
  puts(number, text(site, siteLength), [], room, answered) { provider in
    let request = provider.createCredentialRegistrationRequest(
      challenge: challenge, name: name, userID: user)
    request.displayName = name
    request.userVerificationPreference = .required
    request.attestationPreference = .none
    return request
  }
}
