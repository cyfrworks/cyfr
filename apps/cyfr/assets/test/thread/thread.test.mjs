// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What Aqua shows never takes a person away from what they are doing: a
// thread its turn shows, and a page it opens, are answered to the server
// only while the person is at the turn's thread with nothing over it and
// nothing unsent.

import assert from "node:assert/strict"
import {afterEach, test} from "node:test"

import Thread from "../../js/hooks/thread.js"

const SHOW = {kind: "thread_show", thread: "thread_2"}
const PAGE = {kind: "page_open", to: "/a/@alice/schedules?new="}

// The page with the pane `aqua-pane` on it. `over` are the selectors that
// find something on the page, `ids` the elements it holds by id.
function page({over = [], ids = [], drawn = true, hidden = false, width = 1280, words = "", files = "", box = true} = {}) {
  const pushed = []
  const handlers = {}
  globalThis.window = {innerWidth: width}
  globalThis.sessionStorage = {getItem: () => null}
  globalThis.document = {
    visibilityState: hidden ? "hidden" : "visible",
    getElementById: (id) => (ids.includes(id) ? {} : null),
    querySelector: (selector) => (over.some((one) => selector.split(", ").includes(one)) ? {} : null)
  }
  const el = {
    id: "aqua-pane",
    addEventListener() {},
    checkVisibility: () => drawn,
    querySelector: (selector) =>
      !box ? null : selector.startsWith("textarea") ? {value: words} : {getAttribute: () => files}
  }
  const hook = Object.assign(Object.create(Thread), {
    el,
    handleEvent: (event, fn) => (handlers[event] = fn),
    pushEventTo: (to, event, payload) => pushed.push([event, payload])
  })
  hook.mounted()
  handlers["aqua:intents"]({pane: "aqua-pane", from: "thread_1", intents: [SHOW, PAGE]})
  return pushed
}

const ANSWERED = [
  ["aqua_shows", {...SHOW, from: "thread_1"}],
  ["aqua_shows", {...PAGE, from: "thread_1"}]
]
const WINDOW = '[data-canvas-active][data-canvas-shown="true"]:not([data-canvas-minimised="true"])'

afterEach(() => {
  for (const name of ["window", "document", "sessionStorage"]) delete globalThis[name]
})

for (const [why, at] of [
  ["the person at the thread, nothing over it and nothing unsent", {}],
  ["a box of spaces alone", {words: " \n"}],
  ["a thread that takes no message", {box: false}],
  ["the hand, whose messages cover the canvas and its tinctures", {width: 390, over: [WINDOW]}]
])
  test(`moves the screen: ${why}`, () => assert.deepEqual(page(at), ANSWERED))

for (const [why, at] of [
  ["Settings over it", {ids: ["settings-overlay"]}],
  ["a confirmation or a set-up window open", {over: ["dialog:modal"]}],
  ["a menu or the door open", {over: [":popover-open"]}],
  ["a picture open large", {over: ["#shell-large-view"]}],
  ["the palette open", {over: ['#command-palette[data-open="true"]']}],
  ["New's card of people open", {over: ["#aqua-strip-people"]}],
  ["a tincture full over the canvas", {over: ["#shell-page[data-frame]"]}],
  ["a tincture in a window or a tile", {over: [WINDOW]}],
  ["words unsent in the message box", {words: "And the fer"}],
  ["a file unsent in the message box", {files: "0"}],
  ["the thread out of sight: its steps, a chat or the hand's strip shown", {drawn: false}],
  ["the page in a tab the person is not looking at", {hidden: true}]
])
  test(`leaves the screen where it is: ${why}`, () => assert.deepEqual(page(at), []))
