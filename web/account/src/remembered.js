// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The account that was last signed in to here with a passkey, and which
// passkey that was, kept in this browser's localStorage: so the device page can
// say whose it is and ask that passkey once. It is a memory and proves nothing.
// It goes as its person says that they are somebody else, by a press or by the
// recovery code of another account, and as the account lists the passkey no more.

import {isIdentifier, unb64} from "./encoding.js"

const KEY = "cyfr-account"

/** What `storage` remembers; every call survives a storage that throws or is absent. */
export function remembered(storage) {
  return {
    /** The account `identifier` was signed in to with its passkey `key`. */
    keep({identifier, key: {credential_id}}) {
      try {
        storage.setItem(KEY, JSON.stringify({identifier, key: {credential_id}}))
      } catch (_error) {
        // Forgotten, the device page asks for any passkey.
      }
    },

    /** `{identifier, key: {credential_id}}`, or null. */
    account() {
      try {
        const {identifier, key: {credential_id}} = JSON.parse(storage.getItem(KEY))
        return isIdentifier(identifier) && unb64(credential_id, 1, 1023) ? {identifier, key: {credential_id}} : null
      } catch (_error) {
        return null
      }
    },

    drop() {
      try {
        storage.removeItem(KEY)
      } catch (_error) {
        // A storage that refuses holds nothing.
      }
    }
  }
}
