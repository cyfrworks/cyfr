// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua's page: an address that names a folded part of it, the list of
// programs and keys or Tool Permissions, opens it, and a key's field that changed says so without its value.

import {afterEach, beforeEach, test} from "node:test"
import assert from "node:assert/strict"
import AquaPage, {KEPT_MS, opens} from "../../js/hooks/aqua_page.js"

let frames
let now
const clock = performance.now
beforeEach(() => {
  frames = []
  now = 0
  performance.now = () => now
  globalThis.requestAnimationFrame = (act) => frames.push(act)
})
afterEach(() => {
  performance.now = clock
  delete globalThis.requestAnimationFrame
})
function frame(ms = 16) {
  now += ms
  for (const act of frames.splice(0)) act()
}

function page(hash) {
  const pushed = []
  const scrolled = []
  const listeners = {}
  const win = {
    location: {hash},
    addEventListener: (name, fn) => (listeners["win:" + name] = fn),
    removeEventListener: (name) => delete listeners["win:" + name]
  }
  const el = {
    addEventListener: (name, fn) => (listeners[name] = fn),
    removeEventListener: (name) => delete listeners[name],
    querySelector: (selector) => ({scrollIntoView: () => scrolled.push(selector)})
  }
  const hook = Object.assign(Object.create(AquaPage), {
    el,
    win,
    pushEvent: (event, payload, reply) => {
      pushed.push([event, payload])
      if (reply) reply()
    }
  })
  hook.mounted()
  return {hook, win, pushed, scrolled, listeners}
}

test("only a folded part's own name opens it", () => {
  assert.equal(opens("#aqua-keys"), "connect_open")
  assert.equal(opens("#aqua-programs"), "connect_open")
  assert.equal(opens("#aqua-permissions"), "permissions_open")
  assert.equal(opens("#aqua-crew"), undefined)
  assert.equal(opens(""), undefined)
})

test("an address that names Tool Permissions opens it and keeps it in view while the page draws itself, until the person moves it", () => {
  const {pushed, scrolled, listeners} = page("#aqua-permissions")
  assert.deepEqual(pushed, [["permissions_open", {}]])
  assert.deepEqual(scrolled, ["#aqua-permissions"])
  frame()
  frame()
  assert.equal(scrolled.length, 3)
  listeners["win:wheel"]()
  frame()
  assert.equal(scrolled.length, 3)
  assert.equal(frames.length, 0)
})

test("what an address named is the person's to leave once the page has had its time", () => {
  const {scrolled} = page("#aqua-permissions")
  frame(KEPT_MS + 1)
  assert.equal(scrolled.length, 1)
  assert.equal(frames.length, 0)
})

test("an address that names the keys opens the list and brings them into view", () => {
  const {pushed, scrolled} = page("#aqua-keys")
  assert.deepEqual(pushed, [["connect_open", {}]])
  assert.deepEqual(scrolled, ["#aqua-keys"])
})

test("an address that names nothing of the list opens nothing", () => {
  const {pushed, scrolled} = page("#aqua-advanced")
  assert.deepEqual(pushed, [])
  assert.deepEqual(scrolled, [])
})

test("a fragment set later opens the list too", () => {
  const {win, pushed, listeners} = page("")
  win.location.hash = "#aqua-programs"
  listeners["win:hashchange"]()
  assert.deepEqual(pushed, [["connect_open", {}]])
})

test("a key's field that changed names its provider and sends nothing typed", () => {
  const {pushed, listeners} = page("")
  listeners.input({target: {value: "sk-never-sent", dataset: {keyProvider: "openai"}}})
  assert.deepEqual(pushed, [["key_touched", {provider: "openai"}]])
  assert.equal(JSON.stringify(pushed).includes("sk-never-sent"), false)

  // Another field of the page says nothing.
  listeners.input({target: {value: "x", dataset: {}}})
  assert.equal(pushed.length, 1)
})

test("leaving the page lets go of what it listened to", () => {
  const {hook, listeners} = page("")
  hook.destroyed()
  assert.deepEqual(Object.keys(listeners), [])
})
