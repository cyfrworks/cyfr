// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import CryptoKit
import Foundation

// A seed at rest. The Secure Enclave makes a key for each and gives it to
// nobody: what is kept of it is a block that the same Enclave alone can use.
// The seed is sealed to that key by HPKE. All of it lies in a file, so neither
// a keychain nor an entitlement is needed.

private typealias EnclaveKey = SecureEnclave.P256.KeyAgreement.PrivateKey

private let suite = HPKE.Ciphersuite.P256_SHA256_AES_GCM_256
private let purpose = Data("run.cyfr.app device seed".utf8)

private let seedBytes = 32
/// The seed, and the tag that AES-GCM puts after it.
private let textBytes = seedBytes + 16
/// A point of P-256 as HPKE sends it.
private let pointBytes = 65

/// Seals the seed at `seed` into the `room` bytes at `sealed`, and says how
/// many it took: none where it could not.
@_cdecl("prism_enclave_seal")
func enclaveSeal(
  _ seed: UnsafeMutableRawPointer, _ sealed: UnsafeMutableRawPointer, _ room: Int
) -> Int {
  do {
    // Of its own accord it is for this device alone, while that is unlocked.
    let key = try EnclaveKey()
    var sender = try HPKE.Sender(recipientKey: key.publicKey, ciphersuite: suite, info: purpose)
    let text = try sender.seal(Data(bytesNoCopy: seed, count: seedBytes, deallocator: .none))
    let whole = sender.encapsulatedKey + text + key.dataRepresentation
    guard whole.count <= room else { return 0 }
    whole.copyBytes(to: UnsafeMutableRawBufferPointer(start: sealed, count: room))
    return whole.count
  } catch {
    log.error("The Secure Enclave made no key: \(error, privacy: .public)")
    return 0
  }
}

/// Opens the `length` bytes at `sealed` into the seed at `seed`. They have to
/// be what was sealed, to the byte: CryptoKit ends the process at some blocks
/// that are none of an Enclave's.
@_cdecl("prism_enclave_open")
func enclaveOpen(
  _ sealed: UnsafeRawPointer, _ length: Int, _ seed: UnsafeMutableRawPointer
) -> Bool {
  let whole = Data(bytes: sealed, count: length)
  guard length > pointBytes + textBytes else { return false }
  do {
    let key = try EnclaveKey(dataRepresentation: whole.dropFirst(pointBytes + textBytes))
    var recipient = try HPKE.Recipient(
      privateKey: key, ciphersuite: suite, info: purpose, encapsulatedKey: whole.prefix(pointBytes))
    var opened = try recipient.open(whole.dropFirst(pointBytes).prefix(textBytes))
    defer { opened.resetBytes(in: 0..<opened.count) }
    guard opened.count == seedBytes else { return false }
    opened.copyBytes(to: UnsafeMutableRawBufferPointer(start: seed, count: seedBytes))
    return true
  } catch {
    log.error("The Secure Enclave did not open the key: \(error, privacy: .public)")
    return false
  }
}
