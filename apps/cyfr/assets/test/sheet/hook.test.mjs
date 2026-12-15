// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

import Sheet, {CONTROLS} from "../../js/hooks/sheet.js"

// A page's sheet as LiveView mounts it: a dialog that records whether it
// was shown modal, and the listeners it was given.
const CANCEL = '[["push",{"event":"close"}]]'

function mount({open = false, closed = false} = {}) {
  const listeners = {}
  const ran = []
  const first = {focused: false, focus() { this.focused = true }}
  const sheet = {querySelector: (selector) => (selector === CONTROLS ? first : null)}
  const el = {
    open,
    shown: 0,
    first,
    querySelector: (selector) => (selector === "[data-sheet]" ? sheet : null),
    getAttribute: (name) => (name === "data-cancel" ? CANCEL : null),
    hasAttribute: (name) => name === "data-closed" && closed,
    close() {
      this.open = false
    },
    showModal() {
      this.shown += 1
      this.open = true
    },
    addEventListener: (type, fn) => (listeners[type] = fn)
  }
  const hook = Object.create(Sheet)
  Object.assign(hook, {el, js: () => ({exec: (encoded) => ran.push(encoded)})})
  hook.mounted()
  return {el, listeners, ran}
}

// Review 1143 round two (7): a sheet holds the keyboard. Shown modal, it
// stands in the browser's top layer, over the shell's bars, and all else is
// inert: nothing behind it is pressable.
test("a sheet is shown modal once it is mounted, the focus on its first control", () => {
  const {el} = mount()
  assert.equal(el.shown, 1)
  assert.equal(el.open, true)
  assert.equal(el.first.focused, true)
})

test("a sheet already open is not shown again", () => {
  const {el} = mount({open: true})
  assert.equal(el.shown, 0)
})

// Walk 20, D3: the main menu took no focus. A sheet the page keeps closed is
// shown modal when asked, the focus on its first control, and closed when
// asked, the browser giving the focus back.
test("a sheet kept closed is shown modal and focused only when it is opened, and closes", () => {
  const {el, listeners} = mount({closed: true})
  assert.equal(el.shown, 0)
  listeners["cyfr:open-sheet"]()
  assert.equal(el.shown, 1)
  assert.equal(el.first.focused, true)
  listeners["cyfr:close-sheet"]()
  assert.equal(el.open, false)
})

// Escape is the dialog's cancel, which the browser sends to the topmost
// modal dialog alone: it runs the sheet's own cancel, the server's to
// answer, and never closes the dialog behind its back, so a sheet that
// refuses to close while it sends stays open and modal.
test("Escape runs the sheet's own cancel and never closes it itself", () => {
  const {el, listeners, ran} = mount()
  let prevented = false
  listeners.cancel({preventDefault: () => (prevented = true)})
  assert.equal(prevented, true)
  assert.equal(el.open, true)
  assert.deepEqual(ran, [CANCEL])
})
