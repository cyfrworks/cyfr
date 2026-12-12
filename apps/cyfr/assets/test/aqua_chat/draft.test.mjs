// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A composer's draft outlives its box: the panel closing removes the box,
// and the box mounted again under the same thread has the words back and
// tells the server of them; a send clears it, and another thread's box
// starts empty. Only the browser's storage and document are stood in for.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import AquaChat from "../../js/hooks/aqua_chat.js"

beforeEach(() => {
  const kept = new Map()
  Object.defineProperty(globalThis, "sessionStorage", {
    value: {
      getItem: (key) => (kept.has(key) ? kept.get(key) : null),
      setItem: (key, value) => kept.set(key, String(value)),
      removeItem: (key) => kept.delete(key)
    },
    configurable: true
  })
  globalThis.window = new EventTarget()
  globalThis.document = {activeElement: null}
})

afterEach(() => {
  for (const name of ["sessionStorage", "window", "document"]) delete globalThis[name]
})

// The composer as LiveView mounts it, its textarea naming its thread: what
// the box says the person typed, as the server hears it, is `told`.
function mount(thread) {
  const told = []
  const form = Object.assign(new EventTarget(), {
    querySelector: () => null,
    requestSubmit() {
      this.dispatchEvent(new Event("submit"))
    }
  })
  const el = Object.assign(new EventTarget(), {
    style: {},
    value: "",
    disabled: false,
    dataset: {thread},
    focus() {},
    closest: () => null,
    form
  })
  el.addEventListener("input", () => told.push(el.value))
  const hook = Object.create(AquaChat)
  Object.assign(hook, {el, handleEvent() {}})
  hook.mounted()
  const type = (words) => {
    el.value = words
    el.dispatchEvent(new Event("input", {bubbles: true}))
  }
  return {el, hook, told, type}
}

test("words typed come back, and are told to the server, when the box mounts again under its thread", () => {
  const first = mount("thread-a")
  first.type("half a thought")
  first.hook.destroyed()

  const again = mount("thread-a")
  assert.equal(again.el.value, "half a thought")
  assert.deepEqual(again.told, ["half a thought"])
})

test("a send clears the draft, by Enter or by the form's own submit", () => {
  const first = mount("thread-a")
  first.type("sent at once")
  first.el.dispatchEvent(Object.assign(new Event("keydown"), {key: "Enter"}))
  first.hook.destroyed()
  assert.deepEqual([mount("thread-a").el.value], [""])

  const second = mount("thread-b")
  second.type("sent by the button")
  second.el.form.dispatchEvent(new Event("submit"))
  second.hook.destroyed()
  assert.deepEqual([mount("thread-b").el.value], [""])
})

test("another thread's box starts empty, and a box naming no thread keeps nothing", () => {
  const first = mount("thread-a")
  first.type("for a alone")
  first.hook.destroyed()

  const other = mount("thread-b")
  assert.deepEqual([other.el.value, other.told.length], ["", 0])

  const unnamed = mount(undefined)
  unnamed.type("kept nowhere")
  unnamed.hook.destroyed()
  assert.deepEqual([mount(undefined).el.value, mount("thread-a").el.value], ["", "for a alone"])
})

test("a box whose thread changes in place keeps each thread's draft and puts back the one it now names", () => {
  const pane = mount("thread-a")
  pane.type("for a")

  // The pane opens another thread: the server empties the box.
  pane.el.dataset.thread = "thread-b"
  pane.el.value = ""
  pane.hook.updated()
  assert.equal(pane.el.value, "")
  pane.type("for b")

  pane.el.dataset.thread = "thread-a"
  pane.el.value = ""
  pane.hook.updated()
  assert.deepEqual([pane.el.value, pane.told.at(-1)], ["for a", "for a"])
  pane.hook.destroyed()
  assert.equal(mount("thread-b").el.value, "for b")
})
