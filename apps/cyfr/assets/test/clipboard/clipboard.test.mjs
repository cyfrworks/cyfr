// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

import {COPIED, REFUSED, SAID_MS, copy} from "../../js/clipboard.js"

// A Copy button as `copy_button/1` draws it, and a browser whose clipboard
// takes or refuses a write and whose timers run when told to.
function button(words = "Copy") {
  const label = {textContent: words}
  const said = {textContent: ""}
  const attrs = {}
  const el = {
    label,
    said,
    attrs,
    closest: (selector) => (selector === "[data-copy]" ? el : null),
    querySelector: (selector) =>
      selector === "[data-copy-label]" ? label : selector === "[data-copy-said]" ? said : null,
    setAttribute: (name, value) => (attrs[name] = value),
    removeAttribute: (name) => delete attrs[name]
  }
  return el
}

function browser(write) {
  const timers = []
  const wrote = []
  return {
    wrote,
    timers,
    navigator: write === undefined ? {} : {clipboard: {writeText: (text) => (wrote.push(text), write())}},
    setTimeout: (fn, ms) => timers.push({fn, ms, live: true}) - 1,
    clearTimeout: (id) => timers[id] && (timers[id].live = false),
    run() { for (const t of timers.splice(0)) if (t.live) t.fn() }
  }
}

const press = (el, text = "sk-1") => ({target: el, detail: {text}})

test("a Copy button says Copied where it was pressed, for a moment, then reads as before", async () => {
  const el = button()
  const env = browser(() => Promise.resolve())
  assert.equal(await copy(press(el), env), "copied")
  assert.deepEqual(env.wrote, ["sk-1"])
  assert.equal(el.label.textContent, COPIED)
  assert.equal(el.said.textContent, COPIED)
  assert.equal(el.attrs["data-copied"], "copied")
  assert.deepEqual(env.timers.map((t) => t.ms), [SAID_MS])
  env.run()
  assert.equal(el.label.textContent, "Copy")
  assert.equal(el.said.textContent, "")
  assert.equal("data-copied" in el.attrs, false)
})

test("a write the browser refuses says so on the button", async () => {
  const el = button("Copy link")
  const env = browser(() => Promise.reject(new Error("denied")))
  assert.equal(await copy(press(el), env), "refused")
  assert.equal(el.label.textContent, REFUSED)
  assert.equal(el.said.textContent, REFUSED)
  assert.equal(el.attrs["data-copied"], "refused")
  env.run()
  assert.equal(el.label.textContent, "Copy link")
})

test("a browser with no clipboard to write to says it could not copy", async () => {
  const el = button()
  const env = browser(undefined)
  assert.equal(await copy(press(el), env), "refused")
  assert.equal(el.label.textContent, REFUSED)
})

test("a second press while the answer stands keeps the button's own words to go back to", async () => {
  const el = button()
  const env = browser(() => Promise.resolve())
  await copy(press(el), env)
  await copy(press(el), env)
  assert.equal(el.label.textContent, COPIED)
  assert.equal(env.timers.filter((t) => t.live).length, 1)
  env.run()
  assert.equal(el.label.textContent, "Copy")
})

test("an element that is no Copy button copies and is left as drawn, and so does a copy the server pushed", async () => {
  const env = browser(() => Promise.resolve())
  const icon = {closest: () => null}
  assert.equal(await copy(press(icon, "exec_1"), env), "copied")
  // push_event("clipboard") arrives on the window, which is no element.
  assert.equal(await copy({target: {}, detail: {text: "pushed"}}, env), "copied")
  assert.deepEqual(env.wrote, ["exec_1", "pushed"])
  assert.deepEqual(env.timers, [])
})

test("an event that names no text writes nothing", async () => {
  const env = browser(() => Promise.resolve())
  assert.equal(await copy({target: button(), detail: {}}, env), null)
  assert.deepEqual(env.wrote, [])
})
