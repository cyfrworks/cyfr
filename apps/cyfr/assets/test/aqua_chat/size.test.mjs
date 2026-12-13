// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The composer grows with the words in it, never with its placeholder:
// a browser counts a wrapped placeholder in an empty box's scrollHeight, so
// a long "Write to <name>" in a narrow pane would grow the box to its
// most and push Send below the screen until the person typed. An empty box
// keeps the one row its markup gives. Only the box's measure is stood in
// for: twenty pixels a line, of its words or, when empty, its placeholder.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import AquaChat from "../../js/hooks/aqua_chat.js"

beforeEach(() => {
  Object.defineProperty(globalThis, "sessionStorage", {
    value: {getItem: () => null, setItem() {}, removeItem() {}},
    configurable: true
  })
  globalThis.window = new EventTarget()
  globalThis.document = {activeElement: null}
})

afterEach(() => {
  for (const name of ["sessionStorage", "window", "document"]) delete globalThis[name]
})

const LINE = 20

function mount(placeholderLines) {
  const form = Object.assign(new EventTarget(), {querySelector: () => null, requestSubmit() {}})
  const el = Object.assign(new EventTarget(), {
    style: {},
    value: "",
    disabled: false,
    dataset: {thread: "t", author: "a"},
    selectionEnd: 0,
    clientHeight: LINE,
    focus() {},
    closest: () => null,
    form
  })
  Object.defineProperty(el, "scrollHeight", {
    get: () => LINE * (el.value === "" ? placeholderLines : el.value.split("\n").length)
  })
  const hook = Object.create(AquaChat)
  Object.assign(hook, {el, handleEvent() {}})
  hook.mounted()
  const type = (words) => {
    el.value = words
    el.dispatchEvent(new Event("input", {bubbles: true}))
  }
  return {el, hook, type}
}

test("an empty box whose placeholder wraps to eight lines keeps its one row, with no scrollbar", () => {
  const box = mount(8)
  assert.deepEqual([box.el.style.height, box.el.style.overflowY], ["", "hidden"])
})

test("words grow the box, and emptying it gives back its one row", () => {
  const box = mount(8)
  box.type("one\ntwo\nthree")
  assert.deepEqual([box.el.style.height, box.el.style.overflowY], [`${3 * LINE}px`, ""])
  box.type("")
  assert.deepEqual([box.el.style.height, box.el.style.overflowY], ["", "hidden"])
})
