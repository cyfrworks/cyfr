// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua's page: an address that names the folded list of programs and keys
// opens it, and a key's field that changed says so without its value.

import {test} from "node:test"
import assert from "node:assert/strict"
import AquaPage, {names} from "../../js/hooks/aqua_page.js"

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

test("only the list's own names open it", () => {
  assert.equal(names("#aqua-keys"), true)
  assert.equal(names("#aqua-programs"), true)
  assert.equal(names("#aqua-crew"), false)
  assert.equal(names(""), false)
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
