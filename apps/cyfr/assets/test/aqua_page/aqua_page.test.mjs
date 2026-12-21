// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua's page: an address that names a folded part of it, the list of
// programs and keys or Tool Permissions, opens it, and a key's field that changed says so without its value.

import {afterEach, beforeEach, test} from "node:test"
import assert from "node:assert/strict"
import AquaPage, {opens} from "../../js/hooks/aqua_page.js"

beforeEach(() => { globalThis.document = {activeElement: "body"} })
afterEach(() => { delete globalThis.document })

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
    contains: (at) => at === "the sheet",
    querySelector: (selector) => ({scrollIntoView: () => scrolled.push(selector)})
  }
  const hook = Object.assign(Object.create(AquaPage), {
    el,
    win,
    pushEvent: (event, payload) => pushed.push([event, payload]),
    handleEvent: (event, act) => (listeners[`server:${event}`] = act)
  })
  hook.mounted()
  return {hook, win, pushed, scrolled, listeners, drawn: () => listeners["server:part_drawn"]()}
}

test("only a folded part's own name opens it", () => {
  assert.equal(opens("#aqua-keys"), "connect_open")
  assert.equal(opens("#aqua-programs"), "connect_open")
  assert.equal(opens("#aqua-permissions"), "permissions_open")
  assert.equal(opens("#aqua-crew"), undefined)
  assert.equal(opens(""), undefined)
})

test("an address that names Tool Permissions opens it and brings it to the top once, as it arrives", () => {
  const {pushed, scrolled, drawn} = page("#aqua-permissions")
  assert.deepEqual(pushed, [["permissions_open", {}]])
  assert.deepEqual(scrolled, [])
  drawn()
  assert.deepEqual(scrolled, ["#aqua-permissions"])
  drawn()
  assert.equal(scrolled.length, 1)
})

test("movement before the part arrives prevents the page from being pulled back", () => {
  for (const move of ["wheel", "touchstart", "pointerdown", "keydown"]) {
    const {scrolled, listeners, drawn} = page("#aqua-permissions")
    listeners[`win:${move}`]()
    drawn()
    assert.deepEqual(scrolled, [], move)
  }
})

test("what took the focus on the page is not scrolled away from; the window's own focus is no such thing", () => {
  const sheet = page("#aqua-permissions")
  globalThis.document.activeElement = "the sheet"
  sheet.drawn()
  assert.deepEqual(sheet.scrolled, [])

  globalThis.document.activeElement = "body"
  const {scrolled, drawn} = page("#aqua-permissions")
  globalThis.document.activeElement = "the window's close"
  drawn()
  assert.deepEqual(scrolled, ["#aqua-permissions"])
})

test("an address that names the keys opens the list and brings them into view", () => {
  const {pushed, scrolled, drawn} = page("#aqua-keys")
  drawn()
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
  assert.deepEqual(Object.keys(listeners).filter((name) => !name.startsWith("server:")), [])
})
