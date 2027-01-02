// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The account that was last signed in to here with a passkey, and which
// passkey that was, kept in this browser's localStorage: so the device page can
// say whose it is and ask that passkey once. It is a memory and proves nothing.
// It goes as its person says that they are somebody else, by a press or by the
// recovery code of another account on the way to the app, and as the account's
// own log lists the passkey no more. Another tab may have written here since a
// page read it, so a page has gone only what it names, the account and the
// passkey together (`forget`).
//
// Whoever typed a recovery code and goes on with a passkey instead is expected:
// the next page to ask reads that once. It is a memory only once the passkey was
// used here, since it may be on another computer.
//
// Who changes the account with its recovery code has what is remembered of it
// follow (`follows`): a passkey it lists no more is forgotten.
//
// With the account it keeps that its person answered whether they still have
// their recovery code (`devices.js`), and not what: so that goes as the account
// does.

import {isIdentifier, unb64} from "./encoding.js"

const KEY = "cyfr-account"

/** What `storage` remembers; every call survives a storage that throws or is absent. */
export function remembered(storage) {
  const read = () => {
    try {
      return JSON.parse(storage.getItem(KEY)) ?? {}
    } catch (_error) {
      return {}
    }
  }
  const writes = ({identifier, key: {credential_id}}, more = {}) => {
    try {
      storage.setItem(KEY, JSON.stringify({identifier, key: {credential_id}, ...more}))
    } catch (_error) {
      // Forgotten, the device page asks for any passkey.
    }
  }
  const drop = () => {
    try {
      storage.removeItem(KEY)
    } catch (_error) {
      // A storage that refuses holds nothing.
    }
  }
  return {
    /** The account `identifier` was signed in to with its passkey `key`. */
    keep(account) {
      const {identifier, asked} = read()
      writes(account, identifier === account.identifier && asked !== undefined ? {asked} : {})
    },

    /** Whoever is of `account`, signed in with its passkey, answered for the recovery code that was made at `at`. */
    answers: (account, at) => writes(account, {asked: at}),

    /** Whether who is of the account `identifier` answered here for the recovery code that was made at `at`. */
    answered(identifier, at) {
      const held = read()
      return held.identifier === identifier && held.asked === at
    },

    /** The next page to ask is to ask for `key` of the account `identifier`, in place of whoever was here: but for one of that account that was used here. */
    expects(account) {
      const {identifier, expected} = read()
      if (identifier !== account.identifier || expected) writes(account, {expected: true})
    },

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

    /** The account `identifier` lists `keys` by now, and `added` is the one of them that was added here, or null: where nobody is remembered any more that is the one to ask for. */
    follows(identifier, keys, added) {
      const {identifier: whose, key} = read()
      const isListed = key?.credential_id !== undefined && keys.some(({credential_id}) => credential_id === key.credential_id)
      if (whose === identifier && !isListed) drop()
      if (added && read().identifier === undefined) writes({identifier, key: added})
    },

    /** The passkey `key` of the account `identifier` is asked for no more. Whatever else is here by now stays. */
    forget({identifier, key}) {
      const held = read()
      if (held.identifier === identifier && held.key?.credential_id === key.credential_id) drop()
    },

    /** Whoever is here now is of the account `identifier`: what is remembered of another goes. */
    leaves(identifier) {
      if (read().identifier !== identifier) drop()
    }
  }
}
