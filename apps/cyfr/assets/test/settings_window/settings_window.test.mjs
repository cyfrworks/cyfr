// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, test} from "node:test"

import SettingsWindow from "../../js/hooks/settings_window.js"
import {settingsOpen} from "../../js/hooks/cover.js"
import {desktopKey} from "../../js/hooks/shell_page.js"
import {AquaPanelKeys} from "../../js/aqua_panel/index.js"

const inside = (...selectors) => ({closest: (asked) => (selectors.some((s) => asked.split(", ").includes(s)) ? {} : null)})

// The page with Settings open, `over` standing over it; what its close and
// its first link heard.
function page({over = false} = {}) {
  const win = new EventTarget()
  const doc = new EventTarget()
  const heard = {closed: 0, focused: 0}
  const el = {
    id: "settings-overlay",
    querySelector: (selector) =>
      selector === "#settings-close" ? {click: () => (heard.closed += 1)} : {focus: () => (heard.focused += 1)}
  }
  doc.getElementById = (id) => (id === "settings-overlay" ? el : null)
  doc.querySelector = () => (over ? {} : null)
  globalThis.window = win
  globalThis.document = doc
  const hook = Object.assign(Object.create(SettingsWindow), {el})
  hook.mounted()
  const send = (on, type, props) => {
    const event = new Event(type, {cancelable: true})
    for (const [key, value] of Object.entries(props)) Object.defineProperty(event, key, {value})
    on.dispatchEvent(event)
    return event
  }
  return {
    hook,
    heard,
    key: (key, target = inside(), more = {}) => send(win, "keydown", {key, target, ...more}),
    focus: (target) => send(doc, "focusin", {target})
  }
}

afterEach(() => {
  delete globalThis.window
  delete globalThis.document
})

test("Escape closes Settings, and after it is gone nothing hears the key", () => {
  const {hook, heard, key} = page()
  key("a")
  assert.equal(key("Escape").defaultPrevented, true)
  assert.equal(heard.closed, 1)
  hook.destroyed()
  key("Escape")
  assert.equal(heard.closed, 1)
})

test("an Escape a prompt, the palette or a terminal takes leaves Settings open", () => {
  const over = page({over: true})
  over.key("Escape")
  assert.equal(over.heard.closed, 0)
  const {heard, key} = page()
  key("Escape", inside(".xterm"))
  key("Escape", inside(), {isComposing: true})
  assert.equal(heard.closed, 0)
})

test("under Settings the desktop and Aqua hear no key, and a focus that lands there comes back", () => {
  const {heard, focus} = page()
  assert.equal(settingsOpen(), true)
  for (const key of ["Escape", "Enter", "ArrowLeft"]) assert.equal(desktopKey({key, target: inside()}), false, key)

  const pushed = []
  const aqua = Object.assign(Object.create(AquaPanelKeys), {
    el: {dataset: {}, querySelector: () => null}, pushEvent: (event) => pushed.push(event), handleEvent() {}
  })
  aqua.mounted()
  const toggle = new Event("keydown", {cancelable: true})
  Object.assign(toggle, {key: "j", ctrlKey: true, altKey: false, shiftKey: false, metaKey: false})
  globalThis.window.dispatchEvent(toggle)
  assert.deepEqual(pushed, [])

  focus(inside("#settings-overlay"))
  focus(inside("#command-palette"))
  assert.equal(heard.focused, 0)
  focus(inside("#canvas-dock"))
  assert.equal(heard.focused, 1)
})

// Settings' own address shows the list; where the window is wide enough to
// draw a page beside it, the first page of the list is opened in place of an
// empty one. `at` is the window's `data-at`, `wide` whether the page's side
// is drawn.
function listed({at = "list", wide = true} = {}) {
  const clicks = []
  const link = {href: "/a/home/aqua", click: () => clicks.push(link.href)}
  const el = {
    id: "settings-overlay",
    querySelector: (selector) => {
      if (selector === "#settings-list") return {dataset: {first: "settings-icon-aqua"}}
      if (selector === ".settings-page") return {wide}
      if (selector === '[data-at="list"]') return at === "list" ? {} : null
      return {click() {}, focus() {}}
    }
  }
  const doc = new EventTarget()
  doc.getElementById = (id) => (id === "settings-icon-aqua" ? link : id === "settings-overlay" ? el : null)
  doc.querySelector = () => null
  globalThis.window = new EventTarget()
  globalThis.document = doc
  globalThis.getComputedStyle = (page) => ({display: page.wide ? "flex" : "none"})
  const hook = Object.assign(Object.create(SettingsWindow), {el})
  hook.mounted()
  return {hook, clicks}
}

test("at Settings' own address a wide window opens the first page of the list, once", () => {
  const {hook, clicks} = listed()
  assert.deepEqual(clicks, ["/a/home/aqua"])
  hook.updated()
  assert.deepEqual(clicks, ["/a/home/aqua"], "the same page is not opened again while the move is on its way")
  hook.destroyed()
  delete globalThis.getComputedStyle
})

test("a phone keeps the list, and a page that is open stays", () => {
  const phone = listed({wide: false})
  phone.hook.updated()
  assert.deepEqual(phone.clicks, [])
  phone.hook.destroyed()

  const page = listed({at: "page"})
  assert.deepEqual(page.clicks, [])
  page.hook.destroyed()
  delete globalThis.getComputedStyle
})
