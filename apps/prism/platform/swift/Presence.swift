// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import Foundation
import LocalAuthentication

// Whether the Mac's person is there, by the system's own prompt: Touch ID, or
// whatever else they let unlock this Mac, and their password.

private let policy = LAPolicy.deviceOwnerAuthentication

/// As `macos/presence.rs` reads it.
private enum Kind: Int32 {
  case none, credential, biometric
}

@_cdecl("prism_presence_kind")
func presenceKind() -> Int32 {
  let can = { LAContext().canEvaluatePolicy($0, error: nil) }
  let kind: Kind =
    can(.deviceOwnerAuthenticationWithBiometrics) ? .biometric : can(policy) ? .credential : .none
  return kind.rawValue
}

/// As `macos/presence.rs` reads it.
private enum Answer: Int32 {
  case there, cancelled, failed, lockedOut, unavailable

  init(_ error: Error?) {
    switch (error as? LAError)?.code {
    case .userCancel, .appCancel, .systemCancel, .invalidContext: self = .cancelled
    case .authenticationFailed: self = .failed
    case .biometryLockout: self = .lockedOut
    default: self = .unavailable
    }
  }
}

/// Puts up the prompt `number`, which says that the program is trying to do
/// what the `length` bytes at `reason` say. `answered` is told what came of it,
/// on a thread of the system's.
@_cdecl("prism_presence_ask")
func presenceAsk(
  _ number: UInt64, _ reason: UnsafeRawPointer, _ length: Int,
  _ answered: @escaping Answered
) {
  let reason = String(decoding: UnsafeRawBufferPointer(start: reason, count: length), as: UTF8.self)
  // It is asked on one thread and may be ended on another, which it takes.
  nonisolated(unsafe) let context = LAContext()
  puttingUp(number) { context.invalidate() }
  context.evaluatePolicy(policy, localizedReason: reason) { isThere, error in
    guard isAnswered(number) else { return }
    let answer = isThere ? .there : Answer(error)
    if answer != .there && answer != .cancelled {
      let why = error.map { "\($0)" } ?? "no reason"
      log.error("The system did not show that its person is there: \(why, privacy: .public)")
    }
    answered(number, answer.rawValue, nil, 0)
  }
}
