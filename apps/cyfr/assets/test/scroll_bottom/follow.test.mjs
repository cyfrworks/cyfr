// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import ScrollBottom from "../../js/hooks/scroll_bottom.js"

// The tape as the browser keeps it: `scrollTop` never passes the end. Each
// observer is kept, so a test tells what the browser would, in the
// browser's order.
let sizes
let rows

beforeEach(() => {
  globalThis.ResizeObserver = class {
    constructor(told) {
      sizes = told
    }
    observe() {}
    disconnect() {}
  }
  globalThis.MutationObserver = class {
    constructor(told) {
      rows = told
    }
    observe() {}
    disconnect() {}
  }
})
afterEach(() => {
  delete globalThis.ResizeObserver
  delete globalThis.MutationObserver
})

function tape() {
  let top = 0
  let scrolled = null
  const el = {
    id: "tape",
    children: [],
    scrollHeight: 1000,
    clientHeight: 400,
    get scrollTop() {
      return top
    },
    set scrollTop(to) {
      top = Math.min(to, this.scrollHeight - this.clientHeight)
    },
    addEventListener: (_name, heard) => (scrolled = heard)
  }
  const hook = Object.create(ScrollBottom)
  Object.assign(hook, {el, handleEvent() {}})
  hook.mounted()
  const scrollTo = (to) => {
    el.scrollTop = to
    scrolled()
  }
  const end = () => el.scrollHeight - el.clientHeight
  return {el, scrollTo, end}
}

test("a tape at its end keeps to it through a narrowing, though the browser's own scroll is told first", () => {
  const {el, scrollTo, end} = tape()
  assert.equal(el.scrollTop, 600)

  // Rows wrap taller, the tape grows shorter, and the browser holds the row
  // it was on: 18 pixels further down, and far from the new end.
  el.scrollHeight = 1400
  el.clientHeight = 200
  scrollTo(618)
  sizes()

  assert.equal(el.scrollTop, end())
})

test("a person scrolled up into the history stays there through a narrowing and a new line", () => {
  const {el, scrollTo} = tape()
  scrollTo(100)

  el.scrollHeight = 1400
  el.clientHeight = 200
  scrollTo(110)
  sizes()
  assert.equal(el.scrollTop, 110)

  el.scrollHeight = 1500
  rows([])
  assert.equal(el.scrollTop, 110)
})

test("the follow ends and begins again by the person's scroll after a narrowing", () => {
  const {el, scrollTo, end} = tape()
  el.scrollHeight = 1400
  scrollTo(618)
  sizes()

  scrollTo(300)
  el.scrollHeight = 1500
  rows([])
  assert.equal(el.scrollTop, 300)

  scrollTo(end() - 20)
  el.scrollHeight = 1600
  rows([])
  assert.equal(el.scrollTop, end())
})
