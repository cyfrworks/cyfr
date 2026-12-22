// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

import {reload} from "../../js/reload.js"

function press(on) {
  const did = []
  const event = {
    target: {closest: (selector) => (selector === on ? {} : null)},
    preventDefault: () => did.push("kept from the link")
  }
  reload(event, {location: {reload: () => did.push("reloaded")}})
  return did
}

test("a press of Reload loads the page again in the link's place", () => {
  assert.deepEqual(press("[data-reload]"), ["kept from the link", "reloaded"])
})

test("a press of anything else is left alone", () => {
  assert.deepEqual(press("a[href]"), [])
})
