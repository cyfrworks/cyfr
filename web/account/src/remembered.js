// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The account that was last signed in to here with a passkey, and which
// passkey that was, kept in this browser's localStorage: so the device page can
// say whose it is and ask that passkey once. It is a memory and proves nothing.
// It goes as its person says that they are somebody else, by a press or by the
// recovery code of another account, and as the account lists the passkey no more.
//
// Whoever typed a recovery code and goes on with a passkey instead is expected:
// the next page to ask reads that once. It is a memory only once the passkey was
// used here, since it may be on another computer.

import {isIdentifier, unb64} from "./encoding.js"

const KEY = "cyfr-account"
const ANSWERED = "cyfr-code-question"

/**
 * Whether who is of the account `identifier` was asked in this browser, and
 * answered, if they still have the recovery code that was made at `at`: of the
 * account that answered last. What they answered is not kept.
 */
export function codeQuestion(storage) {
  const about = (identifier, at) => JSON.stringify({identifier, at})
  return {
    isAnswered(identifier, at) {
      try {
        return storage.getItem(ANSWERED) === about(identifier, at)
      } catch (_error) {
        // Asked each time would be no quiet question.
        return true
      }
    },
    answered(identifier, at) {
      try {
        storage.setItem(ANSWERED, about(identifier, at))
      } catch (_error) {
        // It is asked again.
      }
    }
  }
}

/** What `storage` remembers; every call survives a storage that throws or is absent. */
export function remembered(storage) {
  const writes = ({identifier, key: {credential_id}}, more = {}) => {
    try {
      storage.setItem(KEY, JSON.stringify({identifier, key: {credential_id}, ...more}))
    } catch (_error) {
      // Forgotten, the device page asks for any passkey.
    }
  }
  return {
    /** The account `identifier` was signed in to with its passkey `key`. */
    keep: (account) => writes(account),

    /** The next page to ask is to ask for `key` of the account `identifier`, in place of whoever was here. */
    expects: (account) => writes(account, {expected: true}),

    /** `{identifier, key: {credential_id}}`, or null. One that is only expected is answered once. */
    account() {
      try {
        const {identifier, key: {credential_id}, expected} = JSON.parse(storage.getItem(KEY))
        if (expected) storage.removeItem(KEY)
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
