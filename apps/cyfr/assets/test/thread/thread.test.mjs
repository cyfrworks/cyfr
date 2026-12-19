// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a turn of Aqua's asks of the browser never takes the keyboard from
// the person, who may be typing a key into a form: the message box is not
// given the focus, whatever the intent is called.

import assert from "node:assert/strict"
import {afterEach, test} from "node:test"

import Thread from "../../js/hooks/thread.js"

const warn = console.warn
afterEach(() => {
  console.warn = warn
  delete globalThis.sessionStorage
})

test("text is copied, and no intent gives the message box the focus", () => {
  const copied = []
  let focused = 0
  console.warn = () => {}
  globalThis.sessionStorage = {getItem: () => null}
  Object.defineProperty(globalThis, "navigator", {
    value: {clipboard: {writeText: async (text) => copied.push(text)}},
    configurable: true
  })
  const focusing = {focus: () => (focused += 1)}
  const handlers = {}
  const hook = Object.assign(Object.create(Thread), {
    el: {id: "aqua-pane", addEventListener() {}, querySelector: () => focusing, ...focusing},
    handleEvent: (event, fn) => (handlers[event] = fn)
  })
  hook.mounted()

  const kinds = ["copy_clipboard", "overlay_focus_input", "overlay_open", "overlay_close", "anything"]
  handlers["aqua:intents"]({pane: "aqua-pane", intents: kinds.map((kind) => ({kind, text: "friday"}))})
  assert.deepEqual(copied, ["friday"])
  assert.equal(focused, 0)
})
