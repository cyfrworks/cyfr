// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {describe, test} from "node:test"

import {shownTime} from "../../js/local_time.js"
import {keyLabel} from "../../account/pages/common.js"

// The browser's zone, as Node reads it from TZ, set for one call and put back.
function inZone(zone, run) {
  const was = process.env.TZ
  process.env.TZ = zone
  try {
    return run()
  } finally {
    if (was === undefined) delete process.env.TZ
    else process.env.TZ = was
  }
}

describe("the one form of a time a person reads", () => {
  test("is the day and minute in the browser's own zone, with the zone named", () => {
    const at = "2026-12-06T22:22:00Z"
    assert.equal(inZone("Asia/Singapore", () => shownTime(at, "en-GB")), "7 Dec 2026, 06:22 GMT+8")
    assert.equal(inZone("UTC", () => shownTime(at, "en-GB")), "6 Dec 2026, 22:22 UTC")
    assert.equal(inZone("UTC", () => shownTime(new Date(at), "en-GB")), "6 Dec 2026, 22:22 UTC")
  })

  test("carries the second where it is asked for, in the same form", () => {
    const at = "2026-12-06T22:22:43Z"
    // ICU pads the hour or not as the locale's pattern with seconds says: the hour is read, not its pad.
    assert.match(inZone("Asia/Singapore", () => shownTime(at, "en-GB", true)), /^7 Dec 2026, 0?6:22:43 GMT\+8$/u)
    assert.equal(inZone("Asia/Singapore", () => shownTime(at, "en-GB")), "7 Dec 2026, 06:22 GMT+8")
  })

  test("names nothing for a value that is no time", () => {
    assert.equal(shownTime("soon"), null)
    assert.equal(shownTime(undefined), null)
  })

  test("is the form the account pages list a key's addition in", () => {
    const at = "2026-12-06T22:22:00Z"
    const label = inZone("Asia/Singapore", () => keyLabel({kind: "passkey", at, current: false}, "en-GB"))
    assert.equal(label, "Passkey, added 7 Dec 2026, 06:22 GMT+8")
  })
})
