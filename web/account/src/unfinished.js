// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A passkey is made before its account is: whoever closes the page before "I
// saved it" has one that opens nothing and looks like the next. This browser
// notes each from the moment it is made until its code is saved (`attempts.js`),
// and says of one that is dead what it is, and has the browser delete it where
// it can (`signalUnknownCredential`).
//
// That deletes for good, so it is done of a passkey alone whose account can
// never be:
//
// - this browser made it, and noted it. The account service's "not found" by
//   itself is no such word: whoever saved their code in another browser can
//   finish there for a day yet, and a service that was put back to an older
//   copy of itself knows nothing of its newest accounts;
// - no page goes on with it. One that makes an account holds a lock of the
//   browser's (`begins`), which ends with the page, however that ends. What an
//   account is made with is in that page alone, or in an attempt that is kept;
// - no attempt of it is kept, and the account service answers, then and there,
//   that it has no such account.
//
// A browser without such locks deletes nothing.

import {b64} from "./encoding.js"
import {attempts} from "./attempts.js"

const LOCK = "cyfr-account-unfinished:"
/** What the account service refuses to read the log of, and has. */
const THERE = ["gone", "spoiled", "unverified"]

/** The passkeys made in the browser of `env` whose account is not finished. */
export function unfinished(env) {
  const {locks, passkeys} = env
  const kept = attempts(env.storage, env.now)
  const isKept = (identifier) => kept.list().some((attempt) => attempt.identifier === identifier)

  /** Whether the account of `note` can never be, as `directory` answers now: its passkey is told to the browser as one to delete. */
  const isDead = async ({identifier, credential_id}, directory) => {
    if (!locks) return false
    return locks.request(LOCK + identifier, {ifAvailable: true}, async (lock) => {
      if (!lock || isKept(identifier)) return false
      const why = await directory.read(identifier).then(() => "there", (error) => (THERE.includes(error.reason) ? "there" : error.reason))
      if (why === "there") kept.forget(identifier)
      if (why !== "not_found") return false
      await passkeys.unknown(credential_id)
      return true
    })
  }

  return {
    /** This page goes on with the account `identifier`, until it calls what is answered, or is gone. */
    begins(identifier) {
      let ends
      const over = new Promise((does) => (ends = does))
      locks?.request(LOCK + identifier, () => over).catch(() => {})
      return ends
    },

    /** The names of the dead passkeys that nobody was told of yet, each told once. */
    async untold(directory) {
      const names = []
      for (const note of kept.passkeys().filter(({told}) => !told)) {
        if (!(await isDead(note, directory))) continue
        kept.note({...note, told: true})
        names.push(note.name)
      }
      return names
    },

    /**
     * Why the passkey that was `picked` opens nothing, where this browser made
     * it: `never_finished` for a dead one, `unfinished` for one whose account
     * can be finished here. Undefined for any other, and where the service,
     * which `at()` resolves to, has its account or does not answer.
     */
    async why({identifier, credentialId}, at) {
      const note = kept.passkeys().find(({credential_id}) => credential_id === b64(credentialId))
      if (!note && !isKept(identifier)) return undefined
      try {
        const directory = await at()
        if (note && (await isDead(note, directory))) return "never_finished"
        await directory.read(identifier)
      } catch (error) {
        if (error.reason === "not_found") return "unfinished"
      }
      return undefined
    }
  }
}
