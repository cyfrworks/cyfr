// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

import {shutCapsuleMenus} from "../../js/canvas/windows.js"

// N12: the page loses focus to a tincture's frame, whose keys it never
// hears, with a full app's More menu open: the menu shuts and More says it
// is collapsed; a menu never opened, or shut already, is left as it is.
test("a More menu open as the page loses focus to a frame is shut", () => {
  const more = {attributes: {"aria-expanded": "true"}, setAttribute(k, v) { this.attributes[k] = v }}
  const open = {id: "capsule-menu-a", style: {display: "block"}}
  const never = {id: "capsule-menu-b", style: {display: ""}}
  const doc = {
    querySelectorAll: () => [open, never],
    querySelector: (selector) => (selector === '[aria-controls="capsule-menu-a"]' ? more : null)
  }
  shutCapsuleMenus(doc)
  assert.equal(open.style.display, "none")
  assert.equal(more.attributes["aria-expanded"], "false")
  assert.equal(never.style.display, "")
})

test("the open list of shared tinctures closes as the page loses focus to a frame", () => {
  let hidden = 0
  const list = {hidePopover: () => (hidden += 1)}
  shutCapsuleMenus({
    querySelectorAll: () => [],
    querySelector: (selector) => (selector === "#shell-shared:popover-open" ? list : null)
  })
  assert.equal(hidden, 1)
})
