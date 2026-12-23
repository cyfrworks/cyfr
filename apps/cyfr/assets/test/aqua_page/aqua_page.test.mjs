// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua's page: an address that names a part opens every fold around it and
// brings it to the top, Tool Permissions says it was opened, a key's
// field that changed says so without its value.

import {afterEach, beforeEach, test} from "node:test"
import assert from "node:assert/strict"
import AquaPage from "../../js/hooks/aqua_page.js"

// The page's parts: each a fold, but for the keys, inside one.
let parts
let scrolled

const part = (id, up = null) => ({
  id,
  open: false,
  parentElement: {closest: () => up},
  closest() { return id === "aqua-keys" ? up : this },
  scrollIntoView: () => scrolled.push(id)
})

beforeEach(() => {
  scrolled = []
  const programs = part("aqua-connections")
  parts = {"aqua-connections": programs, "aqua-keys": part("aqua-keys", programs), "aqua-permissions": part("aqua-permissions")}
  globalThis.document = {activeElement: "body", getElementById: (id) => parts[id] || null}
})
afterEach(() => { delete globalThis.document })

function page(hash) {
  const pushed = []
  const listeners = {}
  const win = {
    location: {hash},
    addEventListener: (name, fn) => (listeners["win:" + name] = fn),
    removeEventListener: (name) => delete listeners["win:" + name]
  }
  const el = {
    addEventListener: (name, fn) => (listeners[name] = fn),
    removeEventListener: (name) => delete listeners[name],
    contains: (at) => at === "the sheet"
  }
  const hook = Object.assign(Object.create(AquaPage), {
    el,
    win,
    pushEvent: (event, payload) => pushed.push([event, payload]),
    handleEvent: (event, act) => (listeners[`server:${event}`] = act)
  })
  hook.mounted()
  return {hook, win, pushed, listeners, drawn: () => listeners["server:part_drawn"]()}
}

test("an address opens the section it names, or the one around what it names, and brings it to the top", () => {
  page("#aqua-permissions")
  assert.equal(parts["aqua-permissions"].open, true)
  assert.equal(parts["aqua-connections"].open, false)
  page("#aqua-keys")
  assert.equal(parts["aqua-connections"].open, true)
  assert.deepEqual(scrolled, ["aqua-permissions", "aqua-keys"])
})

test("a part that arrives with the page's reads is opened as they are drawn", () => {
  const {"aqua-keys": keys} = parts
  delete parts["aqua-keys"]
  const {drawn} = page("#aqua-keys")
  assert.deepEqual(scrolled, [])
  parts["aqua-keys"] = keys
  drawn()
  assert.equal(parts["aqua-connections"].open, true)
  assert.deepEqual(scrolled, ["aqua-keys"])
})

test("a section the person closed, or a page they moved, is left so", () => {
  for (const move of ["wheel", "touchstart", "pointerdown", "keydown"]) {
    const {listeners, drawn} = page("#aqua-permissions")
    listeners[`win:${move}`]()
    parts["aqua-permissions"].open = false
    scrolled = []
    drawn()
    assert.equal(parts["aqua-permissions"].open, false, move)
    assert.deepEqual(scrolled, [], move)
  }
})

test("what took the focus on the page is not scrolled away from; the window's own focus is no such thing", () => {
  const sheet = page("#aqua-permissions")
  scrolled = []
  globalThis.document.activeElement = "the sheet"
  sheet.drawn()
  assert.deepEqual(scrolled, [])
  globalThis.document.activeElement = "the window's close"
  sheet.drawn()
  assert.deepEqual(scrolled, ["aqua-permissions"])
})

test("an address of nothing on the page, or none, opens nothing; one set later opens its part", () => {
  const {win, listeners} = page("#aqua-default")
  page("")
  assert.deepEqual(scrolled, [])
  win.location.hash = "#aqua-connections"
  listeners["win:hashchange"]()
  assert.equal(parts["aqua-connections"].open, true)
})

test("a press on a link to a section opens it each time, the address moved or not; any other press opens nothing", () => {
  const {listeners} = page("#aqua-permissions")
  const fold = parts["aqua-permissions"]
  const link = {closest: () => ({getAttribute: () => "#aqua-permissions"})}
  for (const press of ["the first", "the second"]) {
    fold.open = false
    scrolled = []
    listeners["win:pointerdown"]()
    listeners.click({target: link})
    assert.equal(fold.open, true, press)
    assert.deepEqual(scrolled, ["aqua-permissions"], press)
  }
  fold.open = false
  listeners.click({target: {closest: () => null}})
  assert.equal(fold.open, false)
})

test("Tool Permissions says it was opened, by a press or again after a reconnect, and no other fold does", () => {
  const {hook, pushed, listeners} = page("")
  listeners.toggle({target: Object.assign(parts["aqua-connections"], {open: true})})
  hook.reconnected()
  listeners.toggle({target: parts["aqua-permissions"]})
  assert.deepEqual(pushed, [])
  listeners.toggle({target: Object.assign(parts["aqua-permissions"], {open: true})})
  hook.reconnected()
  assert.deepEqual(pushed, [["permissions_open", {}], ["permissions_open", {}]])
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

test("what held the focus holds it after a drawing that moved it, and one that left the page takes none", () => {
  const {hook} = page("")
  const focused = []
  const edit = {id: "aqua-card-Coder-edit", focus: () => focused.push("edit")}
  parts[edit.id] = edit
  document.body = {}
  const draw = (at, after) => {
    document.activeElement = at
    hook.beforeUpdate()
    document.activeElement = after
    hook.updated()
  }
  draw(edit, document.body)
  assert.deepEqual(focused, ["edit"])
  // Kept by the drawing, or taken since by something else, it is let be.
  draw(edit, edit)
  draw(edit, {id: "other"})
  delete parts[edit.id]
  draw(edit, document.body)
  draw(document.body, document.body)
  assert.deepEqual(focused, ["edit"])
})

test("a field in a closed fold opens it when the browser or the server refuses it", () => {
  const {listeners} = page("")
  const fold = parts["aqua-connections"]
  listeners.invalid({target: parts["aqua-keys"]})
  assert.equal(fold.open, true)
  fold.open = false
  listeners["server:unfold"]({id: "aqua-connections"})
  assert.equal(fold.open, true)
  // A field under no fold, or a fold gone since, opens nothing.
  listeners.invalid({target: {closest: () => null}})
  listeners["server:unfold"]({id: "gone"})
  assert.deepEqual(scrolled, [])
})
