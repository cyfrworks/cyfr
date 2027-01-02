// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// That somebody answered whether they still have their recovery code
// (`passkeys.js`), kept in this browser's localStorage so that they are not asked
// again for that code. It keeps whose account it was and which code, by when that
// was made, and not what they answered; the last one alone.

const KEY = "cyfr-code-asked"

/** What `storage` keeps of it; both calls survive a storage that throws or is absent. */
export function codeAsked(storage) {
  return {
    /** Who is of the account `identifier` answered for the recovery code that was made at `at`. */
    answers(identifier, at) {
      try {
        storage.setItem(KEY, JSON.stringify([identifier, at]))
      } catch (_error) {
        // They are asked again at the next visit.
      }
    },

    /** Whether who is of the account `identifier` answered here for the recovery code that was made at `at`. */
    answered(identifier, at) {
      try {
        return storage.getItem(KEY) === JSON.stringify([identifier, at])
      } catch (_error) {
        return false
      }
    }
  }
}
