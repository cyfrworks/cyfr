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

// After each send of its pane (`aqua:watch`), the first press, key, paste
// or drop anywhere on the page is told once, as `touched`, carrying
// nothing: the earlier review's second and third faults (a menu opened, a
// picture enlarged, a file pasted) are each a touch, with no list of what
// might be open. Before a send, and for another pane's, nothing is told.
test("a touch after the pane's send is told once, carrying nothing, whatever it touched", () => {
  const listeners = new Map()
  const doc = {
    addEventListener: (kind, fn, capture) => {
      assert.equal(capture, true)
      listeners.set(kind, fn)
    },
    removeEventListener: (kind, fn) => {
      if (listeners.get(kind) === fn) listeners.delete(kind)
    }
  }
  const previous = globalThis.document
  const previousWindow = globalThis.window
  globalThis.document = doc
  globalThis.window = {addEventListener() {}, removeEventListener() {}}
  globalThis.sessionStorage = {getItem: () => null}
  try {
    const pushed = []
    const handlers = {}
    const hook = Object.assign(Object.create(Thread), {
      el: {id: "aqua-pane", addEventListener() {}, removeEventListener() {}},
      handleEvent: (event, fn) => (handlers[event] = fn),
      pushEventTo: (_el, event, payload) => pushed.push([event, payload])
    })
    hook.mounted()
    assert.equal(listeners.size, 0)

    handlers["aqua:watch"]({pane: "another-pane"})
    assert.equal(listeners.size, 0)

    for (const kind of ["click", "keydown", "paste", "drop"]) {
      handlers["aqua:watch"]({pane: "aqua-pane"})
      assert.deepEqual([...listeners.keys()].sort(), ["click", "drop", "keydown", "paste"])
      listeners.get(kind)({type: kind})
      assert.equal(listeners.size, 0, kind)
    }
    assert.deepEqual(pushed, [["touched", {}], ["touched", {}], ["touched", {}], ["touched", {}]])

    handlers["aqua:watch"]({pane: "aqua-pane"})
    hook.destroyed()
    assert.equal(listeners.size, 0)
  } finally {
    globalThis.document = previous
    globalThis.window = previousWindow
  }
})

// The page losing the focus is a touch too: a person at work in a canvas
// app has moved the focus into its frame, whose own keys the page never
// hears, and keeps the link.
test("the page losing the focus after the pane's send is told as a touch", () => {
  const listeners = new Map()
  const previous = globalThis.document
  const previousWindow = globalThis.window
  globalThis.document = {addEventListener() {}, removeEventListener() {}}
  globalThis.window = {
    addEventListener: (kind, fn) => listeners.set(kind, fn),
    removeEventListener: (kind, fn) => listeners.get(kind) === fn && listeners.delete(kind)
  }
  globalThis.sessionStorage = {getItem: () => null}
  try {
    const pushed = []
    const handlers = {}
    const hook = Object.assign(Object.create(Thread), {
      el: {id: "aqua-pane", addEventListener() {}, removeEventListener() {}},
      handleEvent: (event, fn) => (handlers[event] = fn),
      pushEventTo: (_el, event, payload) => pushed.push([event, payload])
    })
    hook.mounted()
    handlers["aqua:watch"]({pane: "aqua-pane"})
    listeners.get("blur")({type: "blur"})
    assert.deepEqual(pushed, [["touched", {}]])
    assert.equal(listeners.has("blur"), false)
  } finally {
    globalThis.document = previous
    globalThis.window = previousWindow
  }
})
