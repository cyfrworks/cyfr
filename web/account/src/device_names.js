// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What each of the CYFR app's devices called itself as this browser put it on
// an account, kept in this browser's localStorage by the account and the kid
// of its key, so that the lists of keys say it too. An account's log is read
// by anybody and for good, so no name is in it and none is sent: any other
// browser lists a device by its code alone. The newest are kept, and one goes
// as a log is seen that lists its key no more, however it was removed.

const KEY = "cyfr-device-names"
const MOST = 64

/** The names `storage` holds; every call survives a storage that throws or is absent. */
export function deviceNames(storage) {
  const read = () => {
    try {
      const kept = JSON.parse(storage.getItem(KEY))
      return Array.isArray(kept) ? kept : []
    } catch (_error) {
      return []
    }
  }
  const write = (named) => {
    try {
      storage.setItem(KEY, JSON.stringify(named))
    } catch (_error) {
      // Unnamed, a device is listed by its code.
    }
  }
  return {
    /** The device `kid` was put on `account` here, and called itself `name`. */
    keep: (account, kid, name) => write([...read().filter((one) => one.kid !== kid), {account, kid, name}].slice(-MOST)),

    /** The names of the keys that the log read to `state` lists, by their kids. Those of its account that it lists no more are kept no longer. */
    listed({identifier, keys}) {
      const kept = read()
      const isListed = ({account, kid}) => account === identifier && keys.some((key) => key.kid === kid)
      const left = kept.filter((one) => one.account !== identifier || isListed(one))
      if (left.length < kept.length) write(left)
      return new Map(left.filter(isListed).map(({kid, name}) => [kid, name]))
    }
  }
}
