// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

// platform.js reads the browser once, as it loads: each case loads a fresh
// copy (its own query) under the navigator it names, and reads the mark it
// sets on the page's root.
async function markFor(userAgentPlatform, legacyPlatform) {
  const stored = Object.getOwnPropertyDescriptor(globalThis, "navigator")
  let mark
  try {
    Object.defineProperty(globalThis, "navigator", {
      configurable: true,
      value: {
        userAgentData: userAgentPlatform ? {platform: userAgentPlatform} : undefined,
        platform: legacyPlatform
      }
    })
    globalThis.document = {
      documentElement: {
        toggleAttribute(name, on) {
          if (name === "data-mac") mark = on
        }
      }
    }
    const {isMac} = await import(
      `../../js/platform.js?${userAgentPlatform}-${legacyPlatform}`
    )
    return {isMac, mark}
  } finally {
    if (stored) Object.defineProperty(globalThis, "navigator", stored)
    else delete globalThis.navigator
    delete globalThis.document
  }
}

for (const [ua, legacy, mac] of [
  // Chromium names the platform in its client hints, as "macOS".
  ["macOS", "MacIntel", true],
  [null, "MacIntel", true],
  [null, "iPhone", true],
  ["Linux", "Linux x86_64", false],
  ["Windows", "Win32", false]
]) {
  test(`a ${ua ?? legacy} keyboard is ${mac ? "" : "not "}a Mac's, on the page's root too`, async () => {
    assert.deepEqual(await markFor(ua, legacy), {isMac: mac, mark: mac})
  })
}
