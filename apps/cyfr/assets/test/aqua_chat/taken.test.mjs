// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// After Aqua takes the person to a thread their message asked for, no box
// holds the keyboard. The page gives it up to the panel's sheet (the
// panel's `aqua:taken`), and the one box the take arrives at, a chat's,
// carries the server's mark (`data-taken`) and mounts without the focus,
// whatever the person presses meanwhile. Every other box, one they open by
// the keyboard after a take to a workspace thread included, takes the
// focus as before. Only the browser's storage and document are stood in for.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import AquaChat from "../../js/hooks/aqua_chat.js"
import {AquaPanelKeys} from "../../js/aqua_panel/index.js"

let listeners
let sheet

beforeEach(() => {
  globalThis.MutationObserver = class {
    observe() {}
    disconnect() {}
  }
  Object.defineProperty(globalThis, "sessionStorage", {
    value: {getItem: () => null, setItem() {}, removeItem() {}},
    configurable: true
  })
  globalThis.window = Object.assign(new EventTarget(), {innerWidth: 1280, innerHeight: 800, matchMedia: () => ({matches: false})})
  listeners = new EventTarget()
  sheet = {id: "aqua-panel-sheet", focus() { document.activeElement = this }}
  globalThis.document = {
    activeElement: null,
    body: {},
    visibilityState: "visible",
    addEventListener: (kind, fn, opts) => listeners.addEventListener(kind, fn, opts),
    removeEventListener: (kind, fn, opts) => listeners.removeEventListener(kind, fn, opts),
    querySelector: () => null,
    getElementById: (id) => (id === "aqua-panel-sheet" ? sheet : null)
  }
})

afterEach(() => {
  for (const name of ["sessionStorage", "window", "document", "MutationObserver"]) delete globalThis[name]
})

// A box as LiveView mounts it, `taken` when the server marked it; `focused`
// counts the focus it took, `sent` the sends an Enter on it made.
function box(thread, taken = false) {
  const form = Object.assign(new EventTarget(), {
    querySelector: () => null,
    sent: 0,
    requestSubmit() { this.sent += 1 }
  })
  const el = Object.assign(new EventTarget(), {
    style: {},
    value: "",
    disabled: false,
    dataset: taken ? {thread, author: "alice", taken: ""} : {thread, author: "alice"},
    focused: 0,
    focus() {
      this.focused += 1
      document.activeElement = this
    },
    blur() { document.activeElement = document.body },
    closest: () => null,
    form
  })
  const hook = Object.assign(Object.create(AquaChat), {el, handleEvent() {}, pushEvent() {}})
  hook.mounted()
  return el
}

// The panel's root as LiveView mounts it, answering the server's events.
function panelRoot() {
  const handlers = {}
  const hook = Object.assign(Object.create(AquaPanelKeys), {
    el: {dataset: {showing: "thread"}, addEventListener() {}},
    pushEvent() {},
    handleEvent: (event, fn) => (handlers[event] = fn)
  })
  hook.mounted()
  return (event) => handlers[event]({})
}

test("Aqua's take gives the keyboard up to the panel's sheet", () => {
  const serve = panelRoot()
  const daily = box("thread_daily")
  assert.equal(document.activeElement, daily)
  serve("aqua:taken")
  assert.equal(document.activeElement, sheet)
})

// The second look's F5a: a press between the take and the chat's box
// mounting, several round trips later, left that box to take the keyboard.
test("the taken chat's box mounts without the focus, a press in between or not, and an Enter reaches no chat", () => {
  const serve = panelRoot()
  box("thread_daily")
  serve("aqua:taken")
  listeners.dispatchEvent(new Event("pointerdown"))
  const chat = box("sth_chat", true)
  assert.equal(chat.focused, 0)
  assert.equal(document.activeElement, sheet)
  // An Enter typed on goes where the focus is, the sheet, and so to no box.
  assert.equal(chat.form.sent, 0)
})

// The second look's F5b: a take to a workspace thread mounts no box, and
// left the next box the person opened by the keyboard without the focus.
test("after a take to a workspace thread, a box the person opens takes the focus", () => {
  const serve = panelRoot()
  box("thread_daily")
  serve("aqua:taken")
  assert.equal(box("sth_chat").focused, 1)
})

test("a box with no mark, the same chat's opened by the person, takes the focus", () => {
  assert.equal(box("sth_chat", true).focused, 0)
  assert.equal(box("sth_chat").focused, 1)
})
