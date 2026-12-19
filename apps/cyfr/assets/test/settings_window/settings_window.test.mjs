// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, test} from "node:test"

import SettingsWindow from "../../js/hooks/settings_window.js"
import SystemLayer from "../../js/system_layer/index.js"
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
      selector === "#settings-list-pages"
        ? null
        : selector === "#settings-close"
          ? {click: () => (heard.closed += 1)}
          : {focus: () => (heard.focused += 1)}
  }
  doc.getElementById = (id) =>
    id === "settings-overlay" ? el : id === "settings-close" ? {click: () => (heard.closed += 1)} : null
  doc.querySelector = () => (over ? {} : null)
  doc.querySelectorAll = () => []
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
    el: {dataset: {}, addEventListener() {}}, pushEvent: (event) => pushed.push(event), handleEvent() {}
  })
  aqua.mounted()
  // What it says first is the screen.
  assert.deepEqual(pushed.splice(0), ["screen"])
  const toggle = new Event("keydown", {cancelable: true})
  Object.assign(toggle, {key: "j", ctrlKey: true, altKey: false, shiftKey: false, metaKey: false})
  globalThis.window.dispatchEvent(toggle)
  assert.deepEqual(pushed, [])

  focus(inside("#settings-overlay"))
  focus(inside("#command-palette"))
  focus(inside("#walkthrough-card"))
  assert.equal(heard.focused, 0)
  focus(inside("#canvas-dock"))
  assert.equal(heard.focused, 1)
})

// Settings with three controls and one in a folded part, whose own line
// `folds` draws, and the dock's two words of what waits drawn over it from
// outside, `unseen` those made invisible: what holds the focus, and a Tab
// pressed there.
function tabs({waits = 2, unseen = [], folds = false} = {}) {
  const win = new EventTarget()
  const doc = new EventTarget()
  const control = (name) => ({
    name,
    getAttribute: () => null,
    checkVisibility: ({visibilityProperty} = {}) => name !== "folded" && !(visibilityProperty && unseen.includes(name)),
    focus: () => (doc.activeElement = at[name])
  })
  const at = {}
  for (const name of ["crumb", "close", "legal", "line", "folded", "sentinel", "waiting", "offers"]) at[name] = control(name)
  at.sentinel.getAttribute = (attr) => (attr === "aria-hidden" ? "true" : null)
  const outside = [at.waiting, at.offers].slice(0, waits)
  const el = {id: "settings-overlay", querySelector: (selector) => (selector === "#settings-list-pages" ? null : at.crumb), querySelectorAll: (selector) => [
    at.sentinel, at.crumb, at.close, at.legal, ...(folds && selector.split(", ").includes("summary") ? [at.line] : []), at.folded
  ]}
  doc.getElementById = (id) => (id === "settings-overlay" ? el : null)
  doc.querySelector = () => null
  doc.querySelectorAll = (selector) => (selector.includes("#canvas-dock-waits") ? outside : [])
  doc.activeElement = null
  globalThis.window = win
  globalThis.document = doc
  const hook = Object.assign(Object.create(SettingsWindow), {el})
  hook.mounted()
  const tab = (from, shiftKey = false) => {
    at[from].focus()
    const event = new Event("keydown", {cancelable: true})
    Object.defineProperty(event, "key", {value: "Tab"})
    Object.defineProperty(event, "shiftKey", {value: shiftKey})
    win.dispatchEvent(event)
    return event.defaultPrevented ? doc.activeElement.name : "the browser's"
  }
  const focusin = (name) => {
    at[name].focus()
    const event = new Event("focusin")
    Object.defineProperty(event, "target", {value: Object.assign(at[name], {closest: () => null})})
    doc.dispatchEvent(event)
    return doc.activeElement.name
  }
  return {hook, tab, focusin}
}

test("Tab goes from Settings' last control to what waits in the dock and round to its first, and Shift+Tab the other way", () => {
  const {hook, tab} = tabs()
  assert.equal(tab("legal"), "waiting")
  assert.equal(tab("waiting"), "offers")
  assert.equal(tab("offers"), "crumb")
  assert.equal(tab("crumb", true), "offers")
  assert.equal(tab("offers", true), "waiting")
  assert.equal(tab("waiting", true), "legal")
  // Inside Settings the browser moves the focus.
  assert.equal(tab("crumb"), "the browser's")
  assert.equal(tab("close", true), "the browser's")
  hook.destroyed()
})

test("what stands outside and is not visible, an unanswered walkthrough's card, stops Tab neither way", () => {
  const {hook, tab} = tabs({unseen: ["waiting", "offers"]})
  assert.equal(tab("legal"), "the browser's")
  assert.equal(tab("crumb", true), "the browser's")
  hook.destroyed()
})

test("the line that folds a part is a stop of its own, and what it folds is none", () => {
  const {hook, tab} = tabs({folds: true})
  assert.equal(tab("legal"), "the browser's")
  assert.equal(tab("line"), "waiting")
  assert.equal(tab("waiting"), "offers")
  assert.equal(tab("offers"), "crumb")
  assert.equal(tab("crumb", true), "offers")
  assert.equal(tab("waiting", true), "line")
  hook.destroyed()
})

test("with nothing waiting Tab is the browser's, and the focus wrap's", () => {
  const {hook, tab} = tabs({waits: 0})
  assert.equal(tab("legal"), "the browser's")
  assert.equal(tab("crumb", true), "the browser's")
  hook.destroyed()
})

test("a focus on what waits in the dock stays there, while one elsewhere outside comes back", () => {
  const {hook, focusin} = tabs({waits: 1})
  assert.equal(focusin("waiting"), "waiting")
  assert.equal(focusin("offers"), "crumb")
  hook.destroyed()
})

// Settings' own address shows the list; where the window is wide enough to
// draw a page beside it, the first page of the list is opened in place of an
// empty one. `at` is the window's `data-at`, `wide` whether the page's side
// is drawn.
function listed({at = "list", wide = true, mount = true, navigate = () => {}} = {}) {
  const clicks = []
  const link = {href: "/a/home/aqua"}
  const el = {
    id: "settings-overlay",
    querySelector: (selector) => {
      if (selector === "#settings-list") return {dataset: {first: "settings-icon-aqua"}}
      if (selector === ".settings-page") return {wide}
      if (selector === "#settings-list-pages") return null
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
  const js = () => ({navigate: (href, opts) => (clicks.push([href, opts]), navigate())})
  const hook = Object.assign(Object.create(SettingsWindow), {el, js})
  if (mount) hook.mounted()
  return {hook, clicks}
}

test("at Settings' own address a wide window opens the first page of the list, once, in that address's place in the history", async () => {
  const {hook, clicks} = listed()
  await null
  assert.deepEqual(clicks, [["/a/home/aqua", {replace: true}]])
  hook.updated()
  await null
  assert.equal(clicks.length, 1, "the same page is not opened again while the move is on its way")
  hook.destroyed()
  delete globalThis.getComputedStyle
})

test("a phone keeps the list, and a page that is open stays", async () => {
  const phone = listed({wide: false})
  phone.hook.updated()
  await null
  assert.deepEqual(phone.clicks, [])
  phone.hook.destroyed()

  const page = listed({at: "page"})
  await null
  assert.deepEqual(page.clicks, [])
  page.hook.destroyed()
  delete globalThis.getComputedStyle
})

// Settings opened from the canvas: its own address is drawn, whose window
// moves on to the first page, and that page asks for a confirmation.
// LiveView mounts a page's hooks in the order they are drawn, the window's
// before the system layer's inside it, and a page left ends the hooks it has
// mounted by then and no later one.
test("one press on a confirmation asks for the passkey's tab once, however often Settings was opened", async () => {
  const opened = []
  const listeners = new Set()
  Object.assign(globalThis, {
    addEventListener() {},
    removeEventListener() {},
    open: (url) => (opened.push(url), opened.length === 1 ? {} : null)
  })

  let shown = null
  const layer = () => {
    const dialog = Object.assign(new EventTarget(), {open: false, querySelector: () => null, querySelectorAll: () => []})
    const own = []
    return Object.assign(Object.create(SystemLayer), {
      el: {id: "system-layer", dataset: {}, querySelector: () => dialog},
      pushEventTo() {},
      handleEvent: (event, act) => {
        own.push({event, act})
        listeners.add(own.at(-1))
      },
      ended: () => own.forEach((listener) => listeners.delete(listener))
    })
  }
  const left = () => shown.hooks.forEach((mounted) => (mounted.destroyed(), mounted.ended?.()))
  const draw = (at) => {
    const {hook} = listed({at, mount: false, navigate: () => {
      left()
      draw("page")
    }})
    const view = (shown = {hooks: []})
    for (const next of [hook, layer()]) {
      view.hooks.push(next)
      next.mounted()
    }
  }

  try {
    for (const _time of [1, 2]) {
      draw("list")
      await null
      await null
      opened.length = 0
      for (const {event, act} of listeners) {
        if (event === "system_layer:hop") act({layer: "system-layer", url: "https://cyfr.run/account/sign#eyJh", ref: "cnr_a"})
      }
      assert.equal(opened.length, 1)
      left()
    }
    assert.equal(listeners.size, 0)
  } finally {
    for (const name of ["open", "addEventListener", "removeEventListener", "getComputedStyle"]) delete globalThis[name]
  }
})

// A move between Settings' pages draws the window anew. The hold of the one
// before it, should its hook not have let go, takes no key and no focus:
// it lets go by itself, and Escape presses the close the page holds now.
test("a hold whose window has left the page takes no Escape, and the close pressed is the page's own now", () => {
  const win = new EventTarget()
  const doc = new EventTarget()
  const pressed = []
  const closeOf = (name) => ({click: () => pressed.push(name)})
  const window_ = (name, connected) => ({id: "settings-overlay", isConnected: connected, querySelector: (selector) => (selector === "#settings-list-pages" ? null : closeOf(name)), querySelectorAll: () => []})
  const old = window_("old", true)
  const fresh = window_("new", true)
  let live = old
  doc.getElementById = (id) => (id === "settings-overlay" ? live : id === "settings-close" ? closeOf(live === old ? "old" : "new") : null)
  doc.querySelector = () => null
  doc.querySelectorAll = () => []
  globalThis.window = win
  globalThis.document = doc
  const mount = (el) => {
    const hook = Object.assign(Object.create(SettingsWindow), {el, js: () => ({navigate() {}})})
    hook.mounted()
    return hook
  }
  mount(old)
  // The page moved: the old window is gone, its hook never told.
  old.isConnected = false
  live = fresh
  mount(fresh)
  const escape = () => {
    const event = new Event("keydown", {cancelable: true})
    Object.defineProperty(event, "key", {value: "Escape"})
    Object.defineProperty(event, "target", {value: {closest: () => null}})
    win.dispatchEvent(event)
  }
  escape()
  assert.deepEqual(pressed, ["new"], "one press, of the close that is on the page")
  escape()
  assert.deepEqual(pressed, ["new", "new"], "and the hold that left has let go for good")
})

// Settings drawn anew for a page, as each move between pages draws it: the
// list's scroll starts at its top, and the open page's row is at `row`.
function drawn(row) {
  const pages = Object.assign(new EventTarget(), {
    scrollTop: 0,
    querySelector: (selector) => (selector === '[aria-current="page"]' ? here : null)
  })
  const here = {
    focused: 0,
    focus: () => (here.focused += 1),
    // In a list 200 high, as far as `nearest` goes.
    scrollIntoView: ({block}) => {
      assert.equal(block, "nearest")
      pages.scrollTop = Math.min(Math.max(pages.scrollTop, row + 36 - 200), row)
    }
  }
  globalThis.window = new EventTarget()
  globalThis.document = Object.assign(new EventTarget(), {getElementById: () => null})
  const el = {id: "settings-overlay", querySelector: (selector) => (selector === "#settings-list-pages" ? pages : null)}
  const hook = Object.assign(Object.create(SettingsWindow), {el})
  hook.mounted()
  const scroll = (top) => {
    pages.scrollTop = top
    pages.dispatchEvent(new Event("scroll"))
  }
  const press = () => {
    const event = new Event("click")
    Object.defineProperty(event, "target", {value: {closest: (selector) => (selector === "a[href]" ? {} : null)}})
    pages.dispatchEvent(event)
  }
  return {hook, pages, here, scroll, press}
}

test("the list keeps its place from page to page, and the open page's row is in sight", () => {
  const first = drawn(0)
  first.scroll(300)
  first.hook.destroyed()

  const next = drawn(400)
  assert.equal(next.pages.scrollTop, 300, "the row is in sight there, so the list stays")
  next.scroll(300)
  next.hook.destroyed()

  // A page come to by another way, its row out of sight there.
  const far = drawn(720)
  assert.equal(far.pages.scrollTop, 556)
  far.hook.destroyed()
})

test("a page opened by its row in the list has the focus on that row, and one opened elsewhere moves none", () => {
  const first = drawn(100)
  assert.equal(first.here.focused, 0)
  first.press()
  first.hook.destroyed()

  const next = drawn(136)
  assert.equal(next.here.focused, 1)
  next.hook.destroyed()

  const elsewhere = drawn(172)
  assert.equal(elsewhere.here.focused, 0)
  elsewhere.hook.destroyed()
})
