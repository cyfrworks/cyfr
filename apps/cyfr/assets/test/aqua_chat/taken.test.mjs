// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// After Aqua takes the person to a thread their message asked for (the
// panel's `aqua:taken`), no box holds the keyboard: whatever held the focus
// lets it go, and the next box to mount, a chat's arriving in a LiveView
// of its own, takes none, once, so keys typed on land in nothing and an
// Enter sends nothing to the chat's people. The person's next press ends
// the hold; a box they open themselves takes the focus as before. Only the
// browser's storage and document are stood in for.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import AquaChat, {holdKeyboard} from "../../js/hooks/aqua_chat.js"

let listeners

beforeEach(() => {
  globalThis.MutationObserver = class {
    observe() {}
    disconnect() {}
  }
  Object.defineProperty(globalThis, "sessionStorage", {
    value: {getItem: () => null, setItem() {}, removeItem() {}},
    configurable: true
  })
  globalThis.window = new EventTarget()
  listeners = new EventTarget()
  globalThis.document = {
    activeElement: null,
    body: {},
    addEventListener: (kind, fn, opts) => listeners.addEventListener(kind, fn, opts),
    removeEventListener: (kind, fn, opts) => listeners.removeEventListener(kind, fn, opts)
  }
})

afterEach(() => {
  for (const name of ["sessionStorage", "window", "document", "MutationObserver"]) delete globalThis[name]
})

// A box as LiveView mounts it; `focused` counts the focus it took.
function box(thread) {
  const form = Object.assign(new EventTarget(), {querySelector: () => null, requestSubmit() {}})
  const el = Object.assign(new EventTarget(), {
    style: {},
    value: "",
    disabled: false,
    dataset: {thread, author: "alice"},
    focused: 0,
    focus() {
      this.focused += 1
      document.activeElement = this
    },
    closest: () => null,
    form
  })
  const hook = Object.assign(Object.create(AquaChat), {el, handleEvent() {}, pushEvent() {}})
  hook.mounted()
  return el
}

test("taken somewhere, the box that held the keyboard lets it go and the next box to mount takes none, once", () => {
  const daily = box("thread_daily")
  assert.equal(daily.focused, 1)
  let blurred = 0
  daily.blur = () => {
    blurred += 1
    document.activeElement = document.body
  }

  holdKeyboard()
  assert.equal(blurred, 1)
  assert.equal(document.activeElement, document.body)

  // The chat it came to mounts its box: no focus.
  const chat = box("sth_chat")
  assert.equal(chat.focused, 0)
  assert.equal(document.activeElement, document.body)

  // Used once: the next box to mount takes the focus as before.
  assert.equal(box("sth_other").focused, 1)
})

test("the person's next press ends the hold, and a box they open takes the focus", () => {
  holdKeyboard()
  listeners.dispatchEvent(new Event("pointerdown"))
  assert.equal(box("sth_chat").focused, 1)
})
