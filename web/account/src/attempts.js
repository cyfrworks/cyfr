// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// An account being made, kept in this browser's localStorage under its
// identifier from "I saved it" until the account is registered, its key appended and its name claimed, so a tab closed on
// the way resumes from the same bytes once the person types their
// recovery code. It holds only what is public once sent: the name, the
// signed genesis and `add_key`, and the step reached; never the code or
// its secret. An attempt older than 24 hours is dropped.
//
// Its passkey exists before that, and may outlive it. So each is noted from the
// moment it is made until its code is saved, and again once its attempt is
// dropped: whose it was to be, its name and its credential id, and whether its
// person was told that it opens nothing (`unfinished.js`).
//
// It holds too when each request that the account service refused as one too
// many may be sent again (`waits`, by the request, in milliseconds), so that
// the page loaded again, or another tab, sends none before. Two tabs keep one
// attempt: what one saves takes no wait of the other's away.

const PREFIX = "cyfr-account-attempt:"
const NOTED = "cyfr-account-unfinished:"
export const LIFETIME_MS = 24 * 60 * 60 * 1000

/** The attempts `storage` holds, over the clock `now`; every call survives a storage that throws or is absent. */
export function attempts(storage, now) {
  const keys = (prefix) => {
    try {
      return Array.from({length: storage.length}, (_, i) => storage.key(i)).filter((key) => key?.startsWith(prefix))
    } catch (_error) {
      return []
    }
  }
  const read = (key) => {
    try {
      return JSON.parse(storage.getItem(key))
    } catch (_error) {
      return null
    }
  }
  const waitsOf = (identifier) => read(PREFIX + identifier)?.waits ?? {}
  const write = (key, value) => {
    try {
      storage.setItem(key, JSON.stringify(value))
    } catch (_error) {
      // Without storage a closed tab cannot resume; the attempt goes on in this one.
    }
  }
  const note = ({identifier, credential_id, name, told}) => write(NOTED + identifier, {identifier, credential_id, name, told})
  const drop = (key) => {
    try {
      storage.removeItem(key)
    } catch (_error) {
      // A storage that refuses keeps nothing worth dropping.
    }
  }

  const list = () => {
    const open = []
    for (const key of keys(PREFIX)) {
      const attempt = read(key)
      if (attempt && typeof attempt.created_at === "number" && now() - attempt.created_at < LIFETIME_MS) {
        open.push(attempt)
        continue
      }
      const made = attempt?.add_key?.key?.credential_id
      if (made) note({...attempt, credential_id: made})
      drop(key)
    }
    return open.sort((a, b) => a.created_at - b.created_at)
  }

  return {
    /** The attempts still open, oldest first; expired or unreadable ones are removed. */
    list,

    /** When each refused request of the attempt `identifier` may be sent again, as any tab saved it. */
    waits: waitsOf,

    save(attempt) {
      const waits = {...waitsOf(attempt.identifier)}
      for (const [request, until] of Object.entries(attempt.waits ?? {})) waits[request] = Math.max(until, waits[request] ?? 0)
      write(PREFIX + attempt.identifier, {...attempt, waits})
    },

    remove(identifier) {
      drop(PREFIX + identifier)
    },

    /** The passkeys noted, each `{identifier, credential_id, name, told}`, those of attempts that are over by now among them. */
    passkeys() {
      list()
      return keys(NOTED).map(read).filter((noted) => noted?.identifier && noted.credential_id)
    },

    note,

    forget(identifier) {
      drop(NOTED + identifier)
    }
  }
}
