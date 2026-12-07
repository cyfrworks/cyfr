// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import ChatSheet from "../../js/hooks/chat_sheet.js"

let focused
beforeEach(() => {
  focused = []
  globalThis.document = {getElementById: (id) => (id === "chat-button" ? {focus: () => focused.push(id)} : null)}
})
afterEach(() => delete globalThis.document)

// The hook on a sheet element that keeps its keydown listeners.
function mount() {
  const listeners = []
  const el = {
    addEventListener: (type, fn) => listeners.push([type, fn]),
    removeEventListener: (type, fn) => listeners.splice(listeners.findIndex(([t, f]) => t === type && f === fn), 1)
  }
  const pushed = []
  const hook = Object.create(ChatSheet)
  Object.assign(hook, {el, pushEvent: (event, payload) => pushed.push([event, payload])})
  hook.mounted()
  const press = (key, extra = {}) => {
    const event = {key, defaultPrevented: false, isComposing: false, prevented: false, ...extra}
    event.preventDefault = () => (event.prevented = true)
    for (const [type, fn] of listeners) if (type === "keydown") fn(event)
    return event
  }
  return {hook, listeners, pushed, press}
}

test("Escape from anywhere inside the sheet closes Chat and gives the focus to its button", () => {
  const {pushed, press} = mount()
  const event = press("Escape")
  assert.deepEqual(pushed, [["close", {}]])
  assert.deepEqual(focused, ["chat-button"])
  assert.equal(event.prevented, true)
})

test("another key, an Escape a control already took, and one typed while composing stay inside", () => {
  const {pushed, press} = mount()
  press("Enter")
  press("Escape", {defaultPrevented: true})
  press("Escape", {isComposing: true})
  assert.deepEqual(pushed, [])
  assert.deepEqual(focused, [])
})

test("the sheet's listener goes with it", () => {
  const {hook, listeners} = mount()
  hook.destroyed()
  assert.equal(listeners.length, 0)
})
