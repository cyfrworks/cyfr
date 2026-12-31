// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The account that a page here has just made a passkey for, told to the device
// page that the same sign-in of the CYFR app goes back to, so that it can say
// who the person is by now. It lies in the tab's own storage, under the
// sign-in's attempt: no other tab and no other sign-in reads it, it goes as the
// sign-in ends, and with the tab at the latest. Never in the page's address,
// where a link that anybody wrote could name anybody.

const KEY = "cyfr-account-made"

/** What `storage`, the tab's, tells of it; every call survives a storage that throws or is absent. */
export function made(storage) {
  const drop = () => {
    try {
      storage.removeItem(KEY)
    } catch (_error) {
      // A storage that refuses holds nothing.
    }
  }
  return {
    /** The sign-in `attempt` goes on with `account`: its `identifier`, what it is `called`, and the `key` of its new passkey. */
    keep(attempt, {identifier, called, key: {credential_id}}) {
      try {
        storage.setItem(KEY, JSON.stringify({attempt, identifier, called, key: {credential_id}}))
      } catch (_error) {
        // Untold, the device page asks for any passkey.
      }
    },

    /** The account that the sign-in `attempt` goes on with, or null. */
    of(attempt) {
      try {
        const kept = JSON.parse(storage.getItem(KEY))
        return kept?.attempt === attempt ? kept : null
      } catch (_error) {
        return null
      }
    },

    drop
  }
}
