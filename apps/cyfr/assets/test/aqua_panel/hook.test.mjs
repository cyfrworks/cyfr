// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, mock, test} from "node:test"

import {AquaFloat, AquaPanel, AquaPanelKeys, AquaStrip, FLOAT_MS, isToggle} from "../../js/aqua_panel/index.js"
import {shownTime} from "../../js/local_time.js"

// A window of `width` by `height`, with no document.
let windowListeners
const documentListeners = {}
function screen(width, height) {
  windowListeners = {}
  globalThis.window = {
    innerWidth: width,
    innerHeight: height,
    addEventListener: (type, fn) => {
      const before = windowListeners[type]
      windowListeners[type] = before ? (event) => (before(event), fn(event)) : fn
    },
    removeEventListener: (type) => delete windowListeners[type],
    matchMedia: () => ({matches: false})
  }
}
beforeEach(() => screen(1280, 800))
afterEach(() => delete globalThis.window)

// The panel as the server renders it: its data attributes, its listeners,
// its message box, and the thread's menu (hidden) with the header's toggle.
function panel(dataset = {}) {
  const listeners = {}
  const box = {focused: false, focus() { this.focused = true }}
  const menu = {hidden: true, focused: false, focus() { this.focused = true }}
  const toggle = {attributes: {}, focused: false, setAttribute(k, v) { this.attributes[k] = v }, focus() { this.focused = true }}
  // The chat's Insert, its list open or not.
  const insert = {open: false, clicks: 0, focused: false, click() { this.clicks++ }, focus() { this.focused = true }}
  const el = {
    dataset: {...dataset},
    addEventListener: (type, fn) => (listeners[type] = fn),
    querySelector: (selector) =>
      selector === (dataset.to === "chat" ? "#shared-more" : "#aqua-panel-pane-menu") ? menu
        : selector === "[data-aqua-menu-toggle]" ? toggle
        : selector === "#aqua-panel-pane-textarea" ? box
        : selector === '#shared-insert[aria-expanded="true"]' && insert.open ? insert
        : null,
    querySelectorAll: (selector) => (selector === "#aqua-panel-pane-menu, #shared-more" ? [menu] : [])
  }
  const pushed = []
  const handlers = {}
  const hook = Object.create(AquaPanel)
  Object.assign(hook, {
    el,
    pushEvent: (event, payload) => pushed.push({event, payload}),
    handleEvent: (event, fn) => (handlers[event] = fn)
  })
  hook.mounted()

  const fire = (type, event) => listeners[type]({preventDefault() {}, type, ...event})
  const serve = (event, payload = {}) => handlers[event](payload)
  return {el, hook, pushed, fire, serve, menu, toggle, insert, box}
}

const TOGGLE = {closest: (selector) => (selector.includes("[data-aqua-menu-toggle]") ? {} : null)}
const IN_MENU = {closest: (selector) => (selector.includes("#aqua-panel-pane-menu") ? {} : null)}
const OUTSIDE = {closest: () => null}

// What a press lands on: an element inside the panel that answers
// `closest` for the selectors it matches.
function target(...matches) {
  return {closest: (selector) => (selector.split(", ").some((s) => matches.includes(s)) ? {dataset: {}} : null)}
}

describe("a press on a link to one of CYFR's pages", () => {
  const PAGE = target("a[data-phx-link]")

  test("in the hand closes the panel, which covers the page it opens", () => {
    screen(390, 844)
    const p = panel()
    p.fire("click", {target: PAGE, detail: 1})
    assert.deepEqual(p.pushed, [{event: "close", payload: {}}])
  })

  test("pressed to open elsewhere, or no link at all, leaves it open", () => {
    screen(390, 844)
    const p = panel()
    for (const held of ["ctrlKey", "metaKey", "shiftKey"]) p.fire("click", {target: PAGE, detail: 1, [held]: true})
    p.fire("click", {target: target("a"), detail: 1})
    assert.deepEqual(p.pushed, [])
  })

  test("on the desk leaves it open, beside the page", () => {
    const p = panel()
    p.fire("click", {target: PAGE, detail: 1})
    assert.deepEqual(p.pushed, [])
  })
})

describe("Escape", () => {
  test("from anywhere inside closes the panel, unless something inside took it", () => {
    const p = panel()
    let prevented = false
    p.fire("keydown", {key: "Escape", preventDefault: () => (prevented = true)})
    p.fire("keydown", {key: "Escape", defaultPrevented: true})
    p.fire("keydown", {key: "Escape", isComposing: true})
    p.fire("keydown", {key: "Enter"})
    assert.equal(prevented, true)
    assert.deepEqual(p.pushed, [{event: "close", payload: {}}])
  })

  test("in a dialog the panel holds, is that dialog's alone: the panel stays open", () => {
    const p = panel()
    const large = {}
    const inLarge = {closest: (selector) => (selector === '[role="dialog"]' ? large : null)}
    const inPanel = {closest: (selector) => (selector === '[role="dialog"]' ? p.el : null)}
    let prevented = false
    p.fire("keydown", {key: "Escape", target: inLarge, preventDefault: () => (prevented = true)})
    assert.equal(prevented, false, "the dialog's own binding still hears it")
    assert.deepEqual(p.pushed, [])
    p.fire("keydown", {key: "Escape", target: inPanel})
    assert.deepEqual(p.pushed, [{event: "close", payload: {}}])
  })

  test("with the chat's Insert list open, closes that list alone and gives focus to Insert", () => {
    const p = panel({to: "chat"})
    p.insert.open = true
    p.fire("keydown", {key: "Escape"})
    assert.equal(p.insert.clicks, 1)
    assert.equal(p.insert.focused, true)
    assert.deepEqual(p.pushed, [], "the panel stays open")

    p.insert.open = false
    p.fire("keydown", {key: "Escape"})
    assert.deepEqual(p.pushed, [{event: "close", payload: {}}])

    // Left open on the chat tab, it is not in sight on Aqua's.
    const aqua = panel({to: "aqua"})
    aqua.insert.open = true
    aqua.fire("keydown", {key: "Escape"})
    assert.equal(aqua.insert.clicks, 0)
    assert.deepEqual(aqua.pushed, [{event: "close", payload: {}}])
  })

  test("in the hand goes back to the strip, whose screen the panel took", () => {
    screen(390, 844)
    const p = panel()
    p.fire("keydown", {key: "Escape"})
    assert.deepEqual(p.pushed, [{event: "strip", payload: {}}])
  })

  test("with the thread's menu open, closes the menu alone and gives focus to its toggle", () => {
    const p = panel()
    p.fire("click", {target: TOGGLE})
    p.fire("keydown", {key: "Escape"})
    assert.equal(p.menu.hidden, true)
    assert.equal(p.toggle.focused, true)
    assert.deepEqual(p.pushed, [])
  })
})

describe("the thread's menu", () => {
  test("opens and closes from the header's toggle, which says so", () => {
    const p = panel()
    p.fire("click", {target: TOGGLE})
    assert.equal(p.menu.hidden, false)
    assert.equal(p.toggle.attributes["aria-expanded"], "true")
    p.fire("click", {target: TOGGLE})
    assert.equal(p.menu.hidden, true)
    assert.equal(p.toggle.attributes["aria-expanded"], "false")
  })

  test("a press outside it closes it; a press inside it or on the toggle does not", () => {
    const p = panel()
    p.fire("click", {target: TOGGLE})
    windowListeners.pointerdown({target: IN_MENU})
    windowListeners.pointerdown({target: TOGGLE})
    assert.equal(p.menu.hidden, false)
    windowListeners.pointerdown({target: OUTSIDE})
    assert.equal(p.menu.hidden, true)
  })

  // Archive leaves the thread for today's, whose own Delete would stand
  // where the pointer is.
  test("an act of its own closes it and gives its button the focus, pressed or sent; a press on what it only holds leaves it open", () => {
    const IN_ACT = target("[data-menu-act]", "#aqua-panel-pane-menu", "#shared-more")
    for (const [type, dataset] of [["click", {}], ["submit", {to: "chat"}]]) {
      const p = panel(dataset)
      p.fire("click", {target: TOGGLE})
      p.fire("click", {target: target("#aqua-panel-pane-menu", "#shared-more")})
      assert.equal(p.menu.hidden, false)
      p.fire(type, {target: IN_ACT})
      assert.equal(p.menu.hidden, true, type)
      assert.equal(p.toggle.attributes["aria-expanded"], "false")
      assert.equal(p.toggle.focused, true)
    }
  })

  // Its Archive and Delete are redrawn for the thread that came: pressed by
  // the keyboard, landed on after a delete, or shown by the server.
  test("another thread or chat shown while it is open closes it, the focus it held back on its button; the same one drawn again leaves it open", () => {
    for (const [was, now] of [[{subject: "thread_work"}, {subject: "thread_today"}], [{to: "chat", subject: "sth_a"}, {to: "aqua", subject: "thread_today"}]]) {
      const p = panel(was)
      p.fire("click", {target: TOGGLE})
      p.hook.updated()
      assert.equal(p.menu.hidden, false, "drawn again")
      globalThis.document = {activeElement: target("#aqua-panel-pane-menu", "#shared-more")}
      try {
        Object.assign(p.el.dataset, now)
        p.hook.updated()
      } finally {
        delete globalThis.document
      }
      assert.equal(p.menu.hidden, true)
      assert.equal(p.toggle.attributes["aria-expanded"], "false")
      assert.equal(p.toggle.focused, true)
    }
  })

  test("it takes the focus as it opens, and the focus come to anything but it and its button closes it, so nothing under it is ever the one focused", () => {
    const p = panel({to: "chat"})
    p.fire("click", {target: TOGGLE})
    assert.equal(p.menu.focused, true)
    windowListeners.focusin({target: IN_MENU})
    windowListeners.focusin({target: TOGGLE})
    assert.equal(p.menu.hidden, false)
    windowListeners.focusin({target: OUTSIDE})
    assert.equal(p.menu.hidden, true)
    assert.equal(p.toggle.focused, false, "the focus stays where the person took it")
  })

  // The hand's canvas side holds no menu until it is asked for.
  test("asked for where the panel holds none, it is asked of the server once and opens as it comes, for a thread read for it; another come first, or the focus gone elsewhere, it does not", () => {
    for (const [why, was, now, left, opens] of [
      ["the same thread", "thread_work", "thread_work", false, true],
      ["one the panel had not read", undefined, "thread_work", false, true],
      ["another thread come meanwhile", "thread_work", "thread_read", false, false],
      ["the focus elsewhere", "thread_work", "thread_work", true, false]
    ]) {
      const p = panel({subject: was})
      const menu = p.menu
      const find = p.el.querySelector
      let there = false
      p.el.querySelector = (selector) => (find(selector) === menu && !there ? null : find(selector))
      p.fire("click", {target: TOGGLE})
      p.fire("aqua:menu", {})
      assert.deepEqual(p.pushed, [{event: "menu", payload: {}}])
      p.el.dataset.subject = now
      p.hook.updated()
      if (left) windowListeners.focusin({target: OUTSIDE})
      there = true
      p.fire("aqua:menu", {})
      assert.equal(!menu.hidden, opens, why)
      assert.equal(menu.focused, opens, why)
    }
  })

  test("a press beside it lands on the panel's sheet: the press down leaves it open and moves no focus, and the whole of it closes it alone, the focus on its button", () => {
    const p = panel()
    let kept = 0
    const press = (type) => p.fire(type, {target: p.el, preventDefault: () => kept++})
    p.el.closest = () => null
    press("mousedown")
    press("click")
    assert.equal(kept, 0, "with no menu open the panel's own ground is as any")
    p.fire("click", {target: TOGGLE})
    windowListeners.pointerdown({type: "pointerdown", target: p.el})
    press("mousedown")
    assert.equal(p.menu.hidden, false, "the sheet stays until the press is whole")
    assert.equal(kept, 1)
    press("click")
    assert.equal(p.menu.hidden, true)
    assert.equal(p.toggle.focused, true)
    // A selection begun inside the menu and let go beside it is no press there.
    p.fire("click", {target: TOGGLE})
    p.fire("mousedown", {target: IN_MENU})
    press("click")
    assert.equal(p.menu.hidden, false)
  })

  test("a key beside it, or the desktop's chord from inside it, closes it and reaches nothing else; its own keys, Tab and a key held with others are let by", () => {
    const p = panel()
    const key = (over) => {
      const event = {key: "ArrowRight", target: OUTSIDE, taken: 0, preventDefault() { this.taken++ }, stopImmediatePropagation() { this.taken++ }, ...over}
      windowListeners.keydown(event)
      return event.taken
    }
    assert.equal(key(), 0, "no menu open")
    for (const over of [{target: IN_MENU}, {target: TOGGLE}, {key: "Tab"}, {key: "Control", ctrlKey: true}]) {
      p.fire("click", {target: TOGGLE})
      assert.equal(key(over), 0)
      assert.equal(p.menu.hidden, false)
      p.fire("click", {target: TOGGLE})
    }
    for (const over of [{}, {target: IN_MENU, ctrlKey: true, altKey: true}]) {
      p.toggle.focused = false
      p.fire("click", {target: TOGGLE})
      assert.equal(key(over), 2)
      assert.equal(p.menu.hidden, true)
      assert.equal(p.toggle.focused, true)
    }
  })

  test("a model chosen closes it and gives its button the focus; a field of it typed in leaves it open", () => {
    const p = panel()
    p.fire("click", {target: TOGGLE})
    p.fire("change", {target: target("#aqua-panel-pane-menu, #shared-more", "#aqua-panel-pane-menu")})
    assert.equal(p.menu.hidden, false)
    p.fire("change", {target: target("[data-menu-choice]", "#aqua-panel-pane-menu")})
    assert.equal(p.menu.hidden, true)
    assert.equal(p.toggle.focused, true)
  })

  test("the window losing focus, to a frame whose presses the page never hears, closes it", () => {
    const p = panel()
    p.fire("click", {target: TOGGLE})
    windowListeners.blur()
    assert.equal(p.menu.hidden, true)
  })

  test("the command palette opening closes it", () => {
    let observed = null
    const palette = {dataset: {open: "false"}}
    globalThis.document = {getElementById: (id) => (id === "command-palette" ? palette : null), addEventListener() {}, removeEventListener() {}}
    globalThis.MutationObserver = class {
      constructor(callback) { this.callback = callback }
      observe(el, options) { observed = {el, options, callback: this.callback} }
      disconnect() {}
    }
    try {
      const p = panel()
      assert.equal(observed.el, palette)
      p.fire("click", {target: TOGGLE})
      observed.callback()
      assert.equal(p.menu.hidden, false, "a change that leaves the palette closed leaves the menu")
      palette.dataset.open = "true"
      observed.callback()
      assert.equal(p.menu.hidden, true)
    } finally {
      delete globalThis.document
      delete globalThis.MutationObserver
    }
  })
})

describe("the server's compose", () => {
  test("moves the focus into the message box", () => {
    const p = panel()
    assert.equal(p.box.focused, false)
    p.serve("aqua:compose")
    assert.equal(p.box.focused, true)
    assert.deepEqual(p.pushed, [])
  })
})

describe("Ctrl+J", () => {
  const key = (event) => ({ctrlKey: false, altKey: false, shiftKey: false, metaKey: false, key: "j", ...event})

  test("is Ctrl and J alone", () => {
    assert.equal(isToggle(key({ctrlKey: true})), true)
    assert.equal(isToggle(key({ctrlKey: true, key: "J"})), true)
    assert.equal(isToggle(key({})), false)
    assert.equal(isToggle(key({metaKey: true})), false)
    assert.equal(isToggle(key({ctrlKey: true, shiftKey: true})), false)
    assert.equal(isToggle(key({ctrlKey: true, altKey: true})), false)
    assert.equal(isToggle(key({ctrlKey: true, key: "k"})), false)
  })

  test("sends toggle and keeps the browser's own binding off it", () => {
    const pushed = []
    const hook = Object.create(AquaPanelKeys)
    globalThis.document = {addEventListener() {}, removeEventListener() {}, querySelector: () => null, getElementById: () => null}
    Object.assign(hook, {
      el: {addEventListener() {}},
      pushEvent: (event) => pushed.push(event),
      handleEvent() {}
    })
    hook.mounted()
    let prevented = false
    windowListeners.keydown(key({ctrlKey: true, preventDefault: () => (prevented = true)}))
    windowListeners.keydown(key({preventDefault: () => assert.fail("a plain j is the page's")}))
    assert.deepEqual(pushed, ["screen", "toggle"])
    assert.equal(prevented, true)
    hook.destroyed()
    assert.equal(windowListeners.keydown, undefined)
    delete globalThis.document
  })
})

// The page with the panel's root showing `showing`: the strip with its two
// tabs, New and the thread on screen's row, New's card with its People, and
// the open panel's sheet, each taking the focus as the browser gives it.
describe("the panel's root", () => {
  function before({showing = "list", shown = true} = {}) {
    const pushed = []
    const handlers = {}
    const heard = {}
    const focused = []
    const parts = {}
    const part = (id, inside = []) =>
      (parts[id] = {
        id,
        contains: (node) => [id, ...inside].includes(node?.id),
        closest: (asked) => (parts[asked.slice(1)]?.contains(parts[id]) ? {} : null),
        focus() {
          focused.push(id)
          doc.activeElement = this
        }
      })
    const doc = {
      body: {},
      activeElement: null,
      visibilityState: "visible",
      addEventListener: (type, fn) => (documentListeners[type] = fn),
      removeEventListener: (type) => delete documentListeners[type],
      querySelector: () => null,
      getElementById: (id) => parts[id] ?? null
    }
    doc.activeElement = doc.body
    globalThis.document = doc
    for (const id of ["tab", "row", "row2", "aqua-strip-start", "aqua-panel-people", "message", "elsewhere"]) part(id)
    const strip = part("aqua-strip", ["tab", "row", "row2", "aqua-strip-start"])
    strip.querySelector = (selector) => (selector === '[role="tab"][aria-selected="true"]' ? parts.tab : null)
    // The thread on screen, with a row under each of its two tags.
    strip.querySelectorAll = (selector) => (selector === "ul [aria-current]" && shown ? [parts.row, parts.row2] : [])
    for (const row of [parts.row, parts.row2]) {
      const {closest} = row
      row.closest = (asked) => (["li", "#aqua-strip li"].includes(asked) ? {id: "li-" + row.id} : closest(asked))
    }
    part("aqua-strip-people", ["aqua-panel-people"])
    part("aqua-panel-sheet", ["message"])
    const root = {dataset: {showing}, addEventListener: (type, fn) => (heard[type] = fn)}
    const hook = Object.assign(Object.create(AquaPanelKeys), {
      el: root,
      pushEvent: (event) => pushed.push(event),
      handleEvent: (event, fn) => (handlers[event] = fn)
    })
    hook.mounted()
    assert.deepEqual(pushed.splice(0), ["screen"], "said first")
    return {
      hook, parts, pushed, focused, doc,
      at: () => doc.activeElement?.id,
      turn: (to) => ((root.dataset.showing = to), hook.updated()),
      serve: (event) => handlers[event]({}),
      press: (id) => heard.click({target: parts[id]}),
      key: (key, more = {}) => {
        const event = {key, target: doc.activeElement, preventDefault() { this.defaultPrevented = true }, ...more}
        heard.keydown(event)
        windowListeners.keydown(event)
        return event.defaultPrevented === true
      }
    }
  }

  afterEach(() => delete globalThis.document)

  // The browser's history: entries with their state, and Back, which says
  // the state of the one it comes to.
  function browsing(href) {
    const entries = [{state: {position: 4}}]
    window.location = new URL(href)
    globalThis.history = {
      get state() { return entries.at(-1).state },
      replaceState: (state) => (entries.at(-1).state = state),
      pushState: (state) => entries.push({state})
    }
    return {entries, back: () => (entries.pop(), windowListeners.popstate({state: history.state}))}
  }
  afterEach(() => delete globalThis.history)

  test("in the hand a thread opened from the strip is one entry over the strip's, and Back from it is to the strip", () => {
    screen(390, 800)
    const b = before()
    const {entries, back} = browsing("https://cyfr.test/a/@me/workspace/thr_1")
    b.hook.pushEvent = (event, payload) => b.pushed.push([event, payload])
    b.turn("thread")
    assert.deepEqual(entries.map((e) => e.state), [{position: 4, strip: true}, {position: 4, strip: false}])
    // Back by its head, and another opened: the same entry.
    b.turn("list")
    b.turn("thread")
    assert.equal(entries.length, 2)
    // A page opened from there and left is no way back to the strip.
    history.pushState({position: 5})
    back()
    assert.deepEqual(b.pushed, [])
    back()
    assert.deepEqual(b.pushed, [["strip", {at: "thr_1"}]])
    b.turn("list")
    b.turn("thread")
    assert.equal(entries.length, 2, "and the next thread has an entry again")
    b.hook.destroyed()
    assert.equal(windowListeners.popstate, undefined)
  })

  test("on the desk, where the strip stands beside every thread, the history is left alone", () => {
    const b = before()
    const {entries} = browsing("https://cyfr.test/")
    b.turn("thread")
    assert.equal(entries.length, 1)
    windowListeners.popstate({state: {strip: true}})
    assert.deepEqual(b.pushed, [])
  })

  test("Escape on a canvas in the hand is to the strip, and over a full tincture, a page, a menu or the messages it is theirs", () => {
    const escape = (more = {}) => {
      const event = {key: "Escape", preventDefault() { this.defaultPrevented = true }, ...more}
      windowListeners.keydown(event)
    }
    const at = (width, change = () => {}) => {
      screen(width, 800)
      const b = before({showing: "thread"})
      change(b)
      return b
    }
    const b = at(390)
    escape()
    assert.deepEqual(b.pushed, ["strip"])
    for (const [why, width, change, more] of [
      ["the desk", 1280],
      ["the messages", 390, (c) => (c.hook.el.dataset.open = "true")],
      ["the strip", 390, (c) => (c.hook.el.dataset.showing = "list")],
      ["a full tincture", 390, (c) => (c.parts["shell-page"] = {dataset: {frame: "frm_1"}})],
      ["Settings", 390, (c) => (c.parts["settings-overlay"] = {})],
      ["a menu", 390, (c) => (c.doc.querySelector = (s) => (s.includes(":popover-open") ? {} : null))],
      ["taken already", 390, undefined, {defaultPrevented: true}]
    ]) {
      const c = at(width, change)
      escape(more)
      assert.deepEqual(c.pushed, [], why)
    }
  })

  test("says what the page is to the person at first, at each turn of it, and again to a view that came back", () => {
    const said = []
    screen(390, 800)
    const b = before()
    b.hook.pushEvent = (event, of) => said.push([event, of.posture, of.shown])
    windowListeners.resize()
    assert.deepEqual(said, [], "the same screen says nothing")
    window.innerWidth = 1024
    windowListeners.resize()
    window.innerWidth = 1023
    windowListeners.resize()
    assert.deepEqual(said.splice(0), [["screen", "desk", true], ["screen", "hand", true]])
    b.doc.visibilityState = "hidden"
    documentListeners.visibilitychange()
    b.doc.visibilityState = "visible"
    documentListeners.visibilitychange()
    assert.deepEqual(said.splice(0), [["screen", "hand", false], ["screen", "hand", true]])
    b.hook.disconnected()
    b.hook.reconnected()
    assert.deepEqual(said, [["screen", "hand", true]])
    b.hook.destroyed()
    assert.equal(windowListeners.resize, undefined)
    assert.equal(documentListeners.visibilitychange, undefined)
  })

  test("New's card takes the focus on its People, and Escape inside it puts the card away and nothing beneath it", () => {
    const b = before()
    b.serve("aqua:people")
    assert.equal(b.at(), "aqua-panel-people")
    assert.equal(b.key("Escape"), true)
    assert.deepEqual(b.pushed, ["close_people"])
  })

  test("an Escape something else took, or pressed outside the card, is not the card's", () => {
    for (const [on, more] of [
      ["aqua-panel-people", {defaultPrevented: true}],
      ["aqua-panel-people", {isComposing: true}],
      ["aqua-strip-start", {}],
      ["message", {}]
    ]) {
      const b = before()
      b.parts[on].focus()
      b.key("Escape", more)
      assert.deepEqual(b.pushed, [], JSON.stringify([on, more]))
    }
  })

  test("a press on the canvas, whose frame takes the focus, puts the card away, and another window does not", () => {
    const b = before()
    b.serve("aqua:people")
    windowListeners.blur()
    assert.deepEqual(b.pushed, [], "the window left with the card's focus kept")
    b.doc.activeElement = {tagName: "IFRAME"}
    windowListeners.blur()
    assert.deepEqual(b.pushed, ["close_people"])
    delete b.parts["aqua-strip-people"]
    windowListeners.blur()
    assert.deepEqual(b.pushed, ["close_people"], "with no card there is nothing to put away")
    b.hook.destroyed()
    assert.equal(windowListeners.blur, undefined)
  })

  test("the card gone, the focus it took with it is New's, and one the person put elsewhere stays", () => {
    const b = before()
    b.serve("aqua:people")
    b.doc.activeElement = b.doc.body
    b.serve("aqua:left")
    assert.equal(b.at(), "aqua-strip-start")
    b.parts.message.focus()
    b.serve("aqua:left")
    assert.equal(b.at(), "message")
  })

  test("back at the strip the focus is the row's of the thread on screen, or with none listed the chosen tab's", () => {
    const b = before()
    b.serve("aqua:strip")
    assert.equal(b.at(), "row")
    const none = before({shown: false})
    none.serve("aqua:strip")
    assert.equal(none.at(), "tab")

    // Opened by its row under another heading, it comes back to that one.
    const b2 = before()
    b2.press("row2")
    b2.serve("aqua:strip")
    assert.equal(b2.at(), "row2")
    b2.press("elsewhere")
    b2.serve("aqua:strip")
    assert.equal(b2.at(), "row2")
  })

  test("in the hand a thread come before the person takes the focus the strip held, and no other", () => {
    screen(390, 800)
    browsing("https://cyfr.test/")
    const b = before()
    b.parts.row.focus()
    b.turn("thread")
    assert.equal(b.at(), "aqua-panel-sheet")
    b.parts.message.focus()
    b.hook.updated()
    assert.equal(b.at(), "message", "only as the thread comes")
    b.turn("list")
    b.parts.elsewhere.focus()
    b.turn("thread")
    assert.equal(b.at(), "elsewhere")

    // On the desk the strip stays, and so does the focus in it.
    screen(1280, 800)
    const desk = before()
    desk.parts.row.focus()
    desk.turn("thread")
    assert.equal(desk.at(), "row")
  })

  test("Ctrl+J pressed inside the panel gives the focus back to Aqua's tab, and from the page leaves it", () => {
    const toggle = {ctrlKey: true, altKey: false, shiftKey: false, metaKey: false}
    const b = before({showing: "thread"})
    b.parts["aqua-panel-button"] = b.parts.tab
    b.parts.elsewhere.focus()
    b.key("j", toggle)
    assert.equal(b.at(), "elsewhere")
    b.parts.message.focus()
    b.key("j", toggle)
    assert.equal(b.at(), "tab")
    assert.deepEqual(b.pushed, ["toggle", "toggle"])
  })
})

describe("the strip", () => {
  // The tabs, `n` rows, the row at the list's foot, New and the foot's two:
  // the door's button is not drawn for a person with no athanor of their own
  // while nothing is shared with them.
  function strip(n) {
    const listeners = {}
    const style = {}
    const marks = new Set()
    const doc = (globalThis.document = {
      activeElement: null,
      body: {},
      documentElement: {
        style: {setProperty: (name, value) => (style[name] = value)},
        toggleAttribute: (name, on) => (on ? marks.add(name) : marks.delete(name))
      }
    })
    const button = (id, drawn = true) => {
      const b = {id, drawn, getClientRects: () => (b.drawn ? [{}] : []), focus: () => (doc.activeElement = b), seen: 0}
      b.scrollIntoView = (asked) => {
        assert.deepEqual(asked, {block: "nearest"})
        b.seen += 1
      }
      b.closest = (asked) => (asked === "li" ? {id: "li-" + id} : asked === ".aqua-strip-row" ? b : null)
      return b
    }
    const [aqua, chats, earlier, start, shared, settings] = ["aqua", "chats", "earlier", "start", "shared", "settings"].map((id) => button(id))
    shared.drawn = false
    const rows = Array.from({length: n}, (_, i) => button("row" + i))
    // The list stands from 0 to 440, and shows the first ten rows of 44.
    const now = {tab: aqua, shown: rows[0], more: []}
    const list = {
      scrollTop: 0,
      dataset: {get shown() { return now.shown?.thread ?? now.shown?.id }},
      getBoundingClientRect: () => ({top: 0, bottom: 440}),
      querySelectorAll: (s) => (s === "[aria-current]" ? [now.shown, ...now.more].filter(Boolean) : [])
    }
    rows.forEach((row, i) => (row.getBoundingClientRect = () => ({top: i * 44 - list.scrollTop, bottom: i * 44 + 44 - list.scrollTop, height: 44})))
    const stops = [aqua, chats, ...rows, earlier, start, shared, settings]
    const el = {
      addEventListener: (type, fn) => (listeners[type] = fn),
      contains: (node) => stops.includes(node),
      querySelector: (s) => ({ul: list, '[role="tab"][aria-selected="true"]': now.tab})[s] ?? null,
      querySelectorAll: (s) => (s === "button, a[href]" ? stops : [])
    }
    const handlers = {}
    const hook = Object.assign(Object.create(AquaStrip), {el, handleEvent: (event, fn) => (handlers[event] = fn)})
    hook.mounted()
    const press = (key, more = {}) => {
      const event = {key, target: doc.activeElement, preventDefault() { this.defaultPrevented = true }, ...more}
      listeners.keydown(event)
      return event.defaultPrevented === true
    }
    // What the server's patch changes of the strip.
    const patch = (change) => {
      hook.beforeUpdate()
      change()
      hook.updated()
    }
    return {now, rows, list, aqua, chats, earlier, start, shared, settings, press, patch, doc, style, quiet: () => marks.has("data-strip-quiet"), leave: () => listeners.pointerleave({}), over: (target) => listeners.pointerover({target}), click: (target) => listeners.click({target}), serve: (event, payload) => handlers[event](payload)}
  }

  afterEach(() => delete globalThis.document)

  test("the thread on screen is brought in sight as it comes to be shown, and never under a person scrolling", () => {
    const s = strip(40)
    assert.equal(s.rows[0].seen, 1, "as the strip is drawn")
    s.list.scrollTop = 900
    s.patch(() => {})
    assert.equal(s.rows[0].seen, 1, "a redraw moves nothing")
    assert.equal(s.list.scrollTop, 900)
    s.patch(() => (s.now.shown = s.rows[30]))
    assert.equal(s.rows[30].seen, 1)
    assert.equal(s.list.scrollTop, 900, "from where the list stood")
  })

  test("of a thread's rows under its tags the one pressed stays where it is, and of the others one partly in sight comes before any further off", () => {
    const s = strip(40)
    const seen = (...at) => at.map((i) => s.rows[i].seen)
    // One thread's rows, the first drawn far above the other.
    const twice = (a, b, name = "twice") => {
      for (const row of [s.rows[a], s.rows[b]]) row.thread = name
      Object.assign(s.now, {shown: s.rows[a], more: [s.rows[b]]})
    }
    // The second stands at the list's foot, 13 of its 44 pixels in sight.
    s.list.scrollTop = 25 * 44 - 440 + 13
    s.click(s.rows[25])
    s.patch(() => twice(2, 25))
    assert.deepEqual(seen(2, 25), [0, 0], "the row pressed")
    s.patch(() => Object.assign(s.now, {shown: s.rows[2], more: []}))
    assert.deepEqual(seen(2, 25), [0, 0], "its heading folded")

    // Come to from elsewhere, as by Aqua's word: nothing was pressed now.
    s.patch(() => Object.assign(s.now, {shown: s.rows[20], more: []}))
    s.patch(() => twice(2, 25, "again"))
    assert.deepEqual(seen(2, 25), [0, 1], "the one partly in sight")
    s.patch(() => twice(0, 39, "far"))
    assert.deepEqual(seen(0, 39), [2, 0], "with neither in sight, the first")
  })

  // What opened would lie under them, and a redraw of the row keeps them away.
  test("a row's words go as it is pressed, and come again once the pointer or the keyboard has been elsewhere", () => {
    const s = strip(3)
    const says = (i) => Object.assign(s.rows[i], {querySelector: () => null, toggleAttribute() {}})
    says(0), says(1)
    s.over(s.rows[0])
    assert.equal(s.quiet(), false)
    s.click(s.rows[0])
    assert.equal(s.quiet(), true)
    s.patch(() => {})
    s.over(s.rows[0])
    assert.equal(s.quiet(), true, "the pointer still on it")
    s.over(s.rows[1])
    assert.equal(s.quiet(), false)
    s.click(s.rows[1])
    s.leave()
    assert.equal(s.quiet(), false, "and off the strip")
  })

  test("the keyboard goes to the row a long heading names once it is drawn", () => {
    const s = strip(9)
    s.earlier.focus()
    globalThis.document.getElementById = (id) => (id === "li-row7" ? {querySelector: (q) => (q === "button" ? s.rows[7] : null)} : null)
    s.serve("aqua:row", {row: "li-row7"})
    assert.equal(s.doc.activeElement, s.rows[7])
    s.serve("aqua:row", {row: "gone"})
    assert.equal(s.doc.activeElement, s.rows[7])
  })

  test("another tab's list begins at its top, or at the thread on screen", () => {
    const s = strip(40)
    s.list.scrollTop = 900
    s.patch(() => Object.assign(s.now, {tab: s.chats, shown: null}))
    assert.equal(s.list.scrollTop, 0)
    s.list.scrollTop = 300
    s.patch(() => Object.assign(s.now, {tab: s.aqua, shown: s.rows[30]}))
    assert.equal(s.list.scrollTop, 0)
    assert.equal(s.rows[30].seen, 1)
  })

  test("the arrows, Home and End walk the tabs, the rows, New and the foot, pass what is not drawn and stop at the ends", () => {
    const s = strip(2)
    s.aqua.focus()
    s.press("ArrowUp")
    assert.equal(s.doc.activeElement, s.aqua)
    for (const next of [s.chats, ...s.rows, s.earlier, s.start, s.settings, s.settings]) {
      assert.equal(s.press("ArrowDown"), true)
      assert.equal(s.doc.activeElement, next)
    }
    s.shared.drawn = true
    s.press("ArrowUp")
    assert.equal(s.doc.activeElement, s.shared)
    s.press("Home")
    assert.equal(s.doc.activeElement, s.aqua)
    s.press("End")
    assert.equal(s.doc.activeElement, s.settings)
    for (const held of ["shiftKey", "ctrlKey", "altKey", "metaKey"]) assert.equal(s.press("ArrowUp", {[held]: true}), false)
    assert.equal(s.press("a"), false)
    assert.equal(s.doc.activeElement, s.settings)
  })

  test("a row the patch moved keeps the focus, and one moved elsewhere meanwhile stays there", () => {
    const s = strip(3)
    s.rows[2].focus()
    s.patch(() => (s.doc.activeElement = s.doc.body))
    assert.equal(s.doc.activeElement, s.rows[2])
    const box = {}
    s.patch(() => (s.doc.activeElement = box))
    assert.equal(s.doc.activeElement, box)
  })

  test("a row's words stand at the middle of the row the pointer is at, and say the name where the strip cuts it", () => {
    const s = strip(1)
    const name = {scrollWidth: 126, clientWidth: 126}
    const cut = {}
    Object.assign(s.rows[0], {
      getBoundingClientRect: () => ({top: 100, height: 44}),
      querySelector: (selector) => (selector === ".aqua-strip-name" ? name : null),
      toggleAttribute: (attribute, on) => (cut[attribute] = on)
    })
    s.over(s.rows[0])
    assert.equal(s.style["--strip-tip"], "122px")
    assert.deepEqual(cut, {"data-cut": false})
    name.scrollWidth = 623
    s.over(s.rows[0])
    assert.deepEqual(cut, {"data-cut": true})
    s.over({closest: () => null})
    assert.equal(s.style["--strip-tip"], "122px")
  })
})

describe("the closed panel's floating lines", () => {
  let watcher
  beforeEach(() => {
    mock.timers.enable({apis: ["setTimeout"]})
    globalThis.MutationObserver = class {
      constructor(callback) {
        this.callback = callback
        watcher = this
      }
      observe(target, options) {
        this.target = target
        this.options = options
      }
      disconnect() {
        this.disconnected = true
      }
    }
  })
  afterEach(() => {
    mock.timers.reset()
    delete globalThis.MutationObserver
    delete globalThis.document
  })

  // A line the server put (`[data-afloat-line]`), of the chat `chat` if
  // one is named (`data-afloat-chat`), holding the times `times`: it is its
  // own line, and its fade is an animation the test ends.
  let held
  function line({chat = null, times = []} = {}) {
    const l = {nodeType: 1, removed: false, fades: [], dataset: chat ? {afloatChat: chat} : {}}
    l.closest = (selector) => (selector === "[data-afloat-line]" ? l : null)
    l.querySelectorAll = (selector) => (selector === "time[data-local]" ? times : [])
    l.remove = () => {
      l.removed = true
      held = held.filter((h) => h !== l)
    }
    l.getAnimations = () => l.fades.filter((fade) => !fade.over)
    l.animate = (frames, options) => {
      let end, stop
      const fade = {frames, options, over: false}
      fade.finished = new Promise((resolve, reject) => ((end = resolve), (stop = reject)))
      fade.finish = () => ((fade.over = true), end())
      fade.cancel = () => ((fade.over = true), stop(new Error("cancelled")))
      l.fades.push(fade)
      return fade
    }
    return l
  }

  // The text a line holds, changed: a text node inside it.
  const textOf = (l) => ({nodeType: 3, parentElement: l})
  const LIST = {nodeType: 1, closest: () => null}

  // The layer, holding the lines put in it until each is removed; the
  // server's events reach it through `serve`.
  function floating(dataset = {}, {lines = [], reduced = false} = {}) {
    const handlers = {}
    held = [...lines]
    window.matchMedia = (query) => ({matches: reduced && query.includes("reduce")})
    const el = {
      dataset: {...dataset},
      querySelectorAll: (selector) =>
        selector === "[data-afloat-chat]" ? held.filter((l) => l.dataset.afloatChat) : held.slice()
    }
    const hook = Object.create(AquaFloat)
    Object.assign(hook, {el, handleEvent: (event, fn) => (handlers[event] = fn)})
    hook.mounted()
    const put = (l) => {
      held.push(l)
      watcher.callback([{type: "childList", target: LIST, addedNodes: [l]}])
    }
    const change = (node, type = "characterData") => watcher.callback([{type, target: node, addedNodes: []}])
    const serve = (event, payload) => handlers[event](payload)
    return {hook, el, put, change, serve}
  }

  // A time as the server writes it, in UTC, for the page to write again.
  function time(at) {
    const attributes = {datetime: at, "data-local": "true"}
    return {getAttribute: (name) => attributes[name] ?? null, textContent: at.replace("T", " ").slice(0, 16) + " UTC"}
  }

  test("it watches every change inside it", () => {
    const f = floating()
    assert.equal(watcher.target, f.el)
    assert.deepEqual(watcher.options, {childList: true, subtree: true, characterData: true, attributes: true})
  })

  test("a line put stays until 8 seconds after its last change, then fades out and goes", async () => {
    assert.equal(FLOAT_MS, 8000)
    const f = floating()
    const l = line()
    f.put(l)
    mock.timers.tick(FLOAT_MS - 1)
    assert.equal(l.fades.length, 0)
    // Changed inside, a moment before it would have gone: it stays on.
    f.change(textOf(l))
    mock.timers.tick(FLOAT_MS - 1)
    assert.equal(l.fades.length, 0)
    mock.timers.tick(1)
    assert.equal(l.fades.length, 1)
    assert.deepEqual(l.fades[0].frames, [{opacity: 1}, {opacity: 0}])
    assert.equal(l.removed, false, "fading, not yet gone")
    l.fades[0].finish()
    await Promise.resolve()
    await Promise.resolve()
    assert.equal(l.removed, true)
  })

  test("a line changed while it fades is whole again and stays its time once more", async () => {
    const f = floating()
    const l = line()
    f.put(l)
    mock.timers.tick(FLOAT_MS)
    const fading = l.fades[0]
    f.change(l, "attributes")
    assert.equal(fading.over, true, "the fade is called off")
    await Promise.resolve()
    assert.equal(l.removed, false)
    mock.timers.tick(FLOAT_MS)
    assert.equal(l.fades.length, 2)
  })

  test("lines the server drew before the hook mounted keep their time from the mount", () => {
    const l = line()
    floating({}, {lines: [l]})
    mock.timers.tick(FLOAT_MS - 1)
    assert.equal(l.fades.length, 0)
    mock.timers.tick(1)
    assert.equal(l.fades.length, 1)
  })

  test("the text still being written stays, however long", () => {
    const f = floating()
    // Inside the layer, in no line.
    const writing = line()
    writing.closest = () => null
    f.change(writing, "childList")
    f.change(textOf(writing))
    mock.timers.tick(FLOAT_MS * 10)
    assert.equal(writing.fades.length, 0)
    assert.equal(writing.removed, false)
  })

  test("with reduced motion asked for, a line goes at its time without the fade", () => {
    const f = floating({}, {reduced: true})
    const l = line()
    f.put(l)
    mock.timers.tick(FLOAT_MS)
    assert.equal(l.fades.length, 0)
    assert.equal(l.removed, true)
  })

  test("destroyed, as a lost connection destroys it, it stops watching and takes every line with it, " +
    "a chat's and Aqua's: none stays with nothing left to fade it", () => {
    const f = floating()
    const aqua = line()
    const chat = line({chat: "sth_a"})
    f.put(aqua)
    f.put(chat)
    f.hook.destroyed()
    assert.equal(watcher.disconnected, true)
    assert.equal(aqua.removed, true)
    assert.equal(chat.removed, true)
    assert.equal(f.hook.timers.size, 0)
    mock.timers.tick(FLOAT_MS)
    assert.equal(aqua.fades.length, 0)
    assert.equal(chat.fades.length, 0)
  })

  test("a line put, or drawn before the hook mounted, has its times written in the reader's zone", () => {
    const early = time("2026-12-11T09:30:00Z")
    const late = time("2026-12-11T09:31:00Z")
    const f = floating({}, {lines: [line({chat: "sth_a", times: [early]})]})
    f.put(line({chat: "sth_a", times: [late]}))
    for (const t of [early, late]) {
      assert.notEqual(t.textContent, null)
      assert.doesNotMatch(t.textContent, /^\d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC$/, "the server's form, unwritten")
    }
    assert.equal(late.textContent, shownTime(new Date("2026-12-11T09:31:00Z")))
  })

  test("at the server's word, every line of a chat it does not name goes at once, however many, " +
    "and the other chat's and Aqua's stay their time", () => {
    const f = floating()
    const gone = Array.from({length: 21}, () => line({chat: "sth_a"}))
    const kept = line({chat: "sth_b"})
    const aqua = line()
    for (const l of [...gone, kept, aqua]) f.put(l)
    mock.timers.tick(FLOAT_MS - 1)
    f.serve("aqua:afloat_chats", {chats: ["sth_b", "sth_c"]})
    assert.ok(gone.every((l) => l.removed && l.fades.length === 0), "every line of sth_a, at once, unfaded")
    assert.ok(gone.every((l) => !f.hook.timers.has(l)), "and nothing of them held")
    assert.equal(kept.removed, false)
    assert.equal(aqua.removed, false)
    mock.timers.tick(1)
    assert.equal(kept.fades.length, 1)
    assert.equal(aqua.fades.length, 1)
  })

  test("a chat's line taken down while it fades goes, its fade called off", async () => {
    const f = floating()
    const l = line({chat: "sth_a"})
    f.put(l)
    mock.timers.tick(FLOAT_MS)
    const fading = l.fades[0]
    f.serve("aqua:afloat_chats", {chats: []})
    assert.equal(fading.over, true)
    assert.equal(l.removed, true)
    await Promise.resolve()
  })

  test("a chat's line faded or taken down leaves the layer holding nothing of it", async () => {
    const f = floating()
    const faded = line({chat: "sth_a"})
    const taken = line({chat: "sth_b"})
    f.put(faded)
    f.put(taken)
    f.serve("aqua:afloat_chats", {chats: ["sth_a"]})
    mock.timers.tick(FLOAT_MS)
    faded.fades[0].finish()
    await Promise.resolve()
    await Promise.resolve()
    assert.equal(faded.removed, true)
    assert.equal(taken.removed, true)
    assert.equal(f.hook.timers.size, 0)
  })
})
