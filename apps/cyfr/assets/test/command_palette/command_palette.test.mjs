// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import CommandPalette from "../../js/hooks/command_palette.js"

let keydown, drawer
beforeEach(() => {
  drawer = null
  globalThis.window = {addEventListener: (_type, fn) => (keydown = fn), removeEventListener: () => {}}
  globalThis.document = {querySelector: (selector) => (selector === "#drawer[open]" ? drawer : null)}
})
afterEach(() => {
  delete globalThis.window
  delete globalThis.document
})

// The hook on a palette element whose search field records each focus.
function mount(open) {
  const focused = []
  const field = {focus: () => focused.push("input")}
  const el = {dataset: {open: open ? "true" : "false"}, querySelector: (sel) => (sel === "input" ? field : null)}
  const pushed = []
  const handlers = {}
  const hook = Object.create(CommandPalette)
  Object.assign(hook, {
    el,
    pushEventTo: (target, event, payload) => pushed.push([target, event, payload]),
    handleEvent: (event, handler) => (handlers[event] = handler)
  })
  hook.mounted()
  return {hook, el, focused, pushed, handlers}
}

test("the palette's show_canvas is handed to the desktop's own element", () => {
  const {pushed, handlers} = mount(true)
  handlers.show_canvas({})
  assert.deepEqual(pushed, [["#shell-page", "show_canvas", {}]])
})

// Review 1207, 6: the menu, modal, stood over a palette no key reached.
test("the shortcut pressed in the open menu closes the menu, then opens the palette", () => {
  const {pushed} = mount(false)
  const key = {key: "K", ctrlKey: true, metaKey: true, shiftKey: true, altKey: false, preventDefault: () => {}}
  drawer = {dispatchEvent: (event) => pushed.push(["drawer", event.type])}
  keydown(key)
  assert.deepEqual(pushed.map(([, event]) => event), ["cyfr:close-sheet", "toggle"])
  drawer = null
  keydown(key)
  assert.equal(pushed.length, 3)
})

test("opening the palette puts the focus in its search field", () => {
  const {hook, el, focused} = mount(false)
  el.dataset.open = "true"
  hook.updated()
  assert.deepEqual(focused, ["input"])
})

test("a patch while the palette stays open moves no focus, and a closed palette takes none", () => {
  const {hook, el, focused} = mount(false)
  hook.updated()
  assert.deepEqual(focused, [])
  el.dataset.open = "true"
  hook.updated()
  hook.updated()
  assert.deepEqual(focused, ["input"])
  el.dataset.open = "false"
  hook.updated()
  el.dataset.open = "true"
  hook.updated()
  assert.deepEqual(focused, ["input", "input"])
})
