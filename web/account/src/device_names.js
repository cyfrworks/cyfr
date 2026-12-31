// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What each of the CYFR app's devices called itself as its person let it in
// with this browser, kept in this browser's localStorage by the kid of its
// key, so that the lists of keys say it too. An account's log is read by
// anybody and for good, so no name is in it and none is sent: any other
// browser lists a device by its code alone. The newest are kept, and one that
// is removed here goes.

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
  const without = (kid) => read().filter((one) => one.kid !== kid)
  return {
    of: (kid) => read().find((one) => one.kid === kid)?.name,
    keep: (kid, name) => write([...without(kid), {kid, name}].slice(-MOST)),
    drop: (kid) => write(without(kid))
  }
}
