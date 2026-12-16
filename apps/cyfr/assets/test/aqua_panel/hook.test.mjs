// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, mock, test} from "node:test"

import {AquaFloat, AquaPanel, AquaPanelKeys, AquaStrip, FLOAT_MS, isToggle} from "../../js/aqua_panel/index.js"
import {shownTime} from "../../js/local_time.js"

// A window of `width` by `height`, with no document: no top bar and no
// button, so the area is the whole viewport.
let windowListeners
function screen(width, height) {
  windowListeners = {}
  globalThis.window = {
    innerWidth: width,
    innerHeight: height,
    addEventListener: (type, fn) => (windowListeners[type] = fn),
    removeEventListener: (type) => delete windowListeners[type]
  }
}
beforeEach(() => screen(1280, 800))
afterEach(() => delete globalThis.window)

// The panel as the server renders it: its data attributes, its style the
// hook writes, its listeners, its pointer capture, and the thread's menu
// (hidden) with the header's toggle.
function panel(dataset = {}) {
  const props = {}
  const listeners = {}
  let captured = null
  const menu = {hidden: true}
  const toggle = {attributes: {}, focused: false, setAttribute(k, v) { this.attributes[k] = v }, focus() { this.focused = true }}
  // The chat's Insert, its list open or not.
  const insert = {open: false, clicks: 0, focused: false, click() { this.clicks++ }, focus() { this.focused = true }}
  const el = {
    dataset: {...dataset},
    style: {setProperty: (name, value) => (props[name] = value), removeProperty: (name) => delete props[name]},
    addEventListener: (type, fn) => (listeners[type] = fn),
    querySelector: (selector) =>
      selector === "#aqua-panel-pane-menu" ? menu
        : selector === "[data-aqua-menu-toggle]" ? toggle
        : selector === '#shared-insert[aria-expanded="true"]' && insert.open ? insert
        : null,
    setPointerCapture: (id) => (captured = id),
    hasPointerCapture: (id) => captured === id,
    releasePointerCapture: () => (captured = null)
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

  const drawn = () => ({
    x: parseInt(props["--aqua-x"], 10),
    y: parseInt(props["--aqua-y"], 10),
    w: parseInt(props["--aqua-w"], 10),
    h: parseInt(props["--aqua-h"], 10)
  })
  // The properties the hook has drawn on the panel's style, by name.
  const placed = () => Object.keys(props).sort()
  const fire = (type, event) => listeners[type]({pointerId: 1, button: 0, preventDefault() {}, type, ...event})
  const serve = (event, payload = {}) => handlers[event](payload)
  return {el, hook, pushed, drawn, placed, fire, serve, menu, toggle, insert, captured: () => captured}
}

const TOGGLE = {closest: (selector) => (selector.includes("[data-aqua-menu-toggle]") ? {} : null)}
const IN_MENU = {closest: (selector) => (selector.includes("#aqua-panel-pane-menu") ? {} : null)}
const OUTSIDE = {closest: () => null}

// What a press lands on: an element inside the panel that answers
// `closest` for the selectors it matches.
function target(...matches) {
  return {closest: (selector) => (selector.split(", ").some((s) => matches.includes(s)) ? {dataset: {}} : null)}
}

// The header and an edge where the floating panel was dragged and resized
// from, and the hand's handle.
const HEADER = target("header")
const EDGE = target("[data-aqua-edge]")
const HANDLE = target("[data-aqua-handle]")

function gesture(p, on, from, to, end = "pointerup") {
  p.fire("pointerdown", {target: on, clientX: from[0], clientY: from[1]})
  p.fire("pointermove", {clientX: to[0], clientY: to[1]})
  p.fire(end, {clientX: to[0], clientY: to[1]})
}

describe("on the desk", () => {
  const PLACED = ["--aqua-h", "--aqua-w", "--aqua-x", "--aqua-y"]

  test("the hook places nothing: the stylesheet docks the panel", () => {
    assert.deepEqual(panel().placed(), [])
  })

  test("a press and a travel on its header, its edge or its handle neither moves, sizes nor sends anything", () => {
    const p = panel()
    for (const on of [HEADER, EDGE, HANDLE]) gesture(p, on, [1000, 120], [700, 400])
    assert.equal(p.captured(), null)
    assert.deepEqual(p.placed(), [])
    assert.deepEqual(p.pushed, [])
  })

  test("a window narrowed into the hand draws the sheet, and widened back to the desk takes it off", () => {
    const p = panel()
    window.innerWidth = 1023
    windowListeners.resize()
    assert.deepEqual(p.placed(), PLACED)
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 1023, h: 600})
    window.innerWidth = 1024
    windowListeners.resize()
    assert.deepEqual(p.placed(), [])
  })

  test("it is never marked see-through, on the desk with the pointer away or in the hand", () => {
    const p = panel()
    const marks = [p.el.dataset.aquaIdle]

    window.innerWidth = 390
    windowListeners.resize()
    marks.push(p.el.dataset.aquaIdle)
    assert.deepEqual(marks, [undefined, undefined])
  })
})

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

  test("on the desk leaves it open, docked beside the page", () => {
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

  // The thread shown was deleted and the panel lands on another: the menu
  // of the thread that went does not stand over it.
  test("the server's close_menu, sent where a deleted thread's panel lands, closes it", () => {
    const p = panel()
    p.fire("click", {target: TOGGLE})
    assert.equal(p.menu.hidden, false)
    p.serve("aqua:close_menu")
    assert.equal(p.menu.hidden, true)
    assert.equal(p.toggle.attributes["aria-expanded"], "false")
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

describe("an interrupted pull", () => {
  beforeEach(() => screen(390, 800))

  // A pull under way, 145 up from where it started.
  function pulling() {
    const p = panel()
    p.fire("pointerdown", {target: HANDLE, clientX: 195, clientY: 205})
    p.fire("pointermove", {clientX: 195, clientY: 60})
    assert.equal(p.captured(), 1)
    assert.deepEqual(p.drawn(), {x: 0, y: 55, w: 390, h: 745})
    return p
  }

  // The sheet is back at rest, nothing sent, and the next pull settles.
  function recovered(p) {
    assert.equal(p.captured(), null)
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 390, h: 600})
    assert.deepEqual(p.pushed, [])
    p.fire("pointerdown", {target: HANDLE, pointerId: 2, clientX: 195, clientY: 205})
    p.fire("pointermove", {pointerId: 2, clientX: 195, clientY: 60})
    p.fire("pointerup", {pointerId: 2, clientX: 195, clientY: 60})
    assert.deepEqual(p.drawn(), {x: 0, y: 0, w: 390, h: 800})
  }

  for (const [name, interrupt] of [
    ["is cancelled", (p) => p.fire("pointercancel", {})],
    ["loses its capture", (p) => p.fire("lostpointercapture", {})],
    ["loses the window's focus", () => windowListeners.blur()],
    ["has its socket drop", (p) => p.hook.disconnected()]
  ]) {
    test(`ends when it ${name}`, () => {
      const p = pulling()
      interrupt(p)
      recovered(p)
    })
  }

  test("ends when the page is hidden", () => {
    let onVisibility = null
    globalThis.document = {
      visibilityState: "visible",
      getElementById: () => null,
      addEventListener: (type, fn) => type === "visibilitychange" && (onVisibility = fn),
      removeEventListener() {}
    }
    try {
      const p = pulling()
      onVisibility()
      assert.equal(p.captured(), 1, "visible again is no interruption")
      globalThis.document.visibilityState = "hidden"
      onVisibility()
      recovered(p)
    } finally {
      delete globalThis.document
    }
  })

  test("a cancel of another pointer leaves it running", () => {
    const p = pulling()
    p.fire("pointercancel", {pointerId: 9})
    assert.equal(p.captured(), 1)
  })

  test("a release anywhere, outside the window included, settles it", () => {
    const p = pulling()
    windowListeners.pointerup({pointerId: 1, clientX: 195, clientY: 60})
    assert.equal(p.captured(), null)
    assert.deepEqual(p.drawn(), {x: 0, y: 0, w: 390, h: 800})
    assert.equal(windowListeners.pointerup, undefined, "the release listener goes with the pull")
  })
})

describe("in the hand", () => {
  beforeEach(() => screen(390, 800))

  test("a sheet at three-quarters height from the bottom, which its header and edges do not move", () => {
    const p = panel()
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 390, h: 600})
    gesture(p, HEADER, [200, 220], [100, 100])
    gesture(p, EDGE, [380, 790], [200, 500])
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 390, h: 600})
    assert.deepEqual(p.pushed, [])
  })

  test("its handle pulls it to full height and back", () => {
    const p = panel()
    gesture(p, HANDLE, [195, 205], [195, 60])
    assert.deepEqual(p.drawn(), {x: 0, y: 0, w: 390, h: 800})
    gesture(p, HANDLE, [195, 5], [195, 200])
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 390, h: 600})
    assert.deepEqual(p.pushed, [])
  })

  test("pulled down, it closes", () => {
    const p = panel()
    gesture(p, HANDLE, [195, 205], [195, 500])
    assert.deepEqual(p.pushed, [{event: "close", payload: {}}])
  })

  // N22: a press of Change height switches the sheet once, between rest
  // and full, whether the browser sends the press's click to the sheet
  // that captured the pointer (a mouse) or to the handle (a touch); Enter
  // or Space on the handle, a click with no press, switches it too.
  test("a press of its handle switches it between rest and full, once", () => {
    const p = panel()
    const press = (clickOn) => {
      p.fire("pointerdown", {target: HANDLE, clientX: 195, clientY: 205})
      p.fire("pointerup", {target: HANDLE, clientX: 195, clientY: 206})
      p.fire("click", {target: clickOn})
    }
    press(OUTSIDE)
    assert.deepEqual(p.drawn(), {x: 0, y: 0, w: 390, h: 800})
    press(HANDLE)
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 390, h: 600})
    p.fire("click", {target: HANDLE, detail: 0})
    assert.deepEqual(p.drawn(), {x: 0, y: 0, w: 390, h: 800})
    // A tap that makes no click leaves Enter its own switch.
    p.fire("pointerdown", {target: HANDLE, clientX: 195, clientY: 5})
    p.fire("pointerup", {target: HANDLE, clientX: 195, clientY: 5})
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 390, h: 600})
    p.fire("click", {target: HANDLE, detail: 0})
    assert.deepEqual(p.drawn(), {x: 0, y: 0, w: 390, h: 800})
    assert.equal(p.captured(), null)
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
    Object.assign(hook, {el: {querySelector: () => null}, pushEvent: (event) => pushed.push(event), handleEvent() {}})
    hook.mounted()
    let prevented = false
    windowListeners.keydown(key({ctrlKey: true, preventDefault: () => (prevented = true)}))
    windowListeners.keydown(key({preventDefault: () => assert.fail("a plain j is the page's")}))
    assert.deepEqual(pushed, ["toggle"])
    assert.equal(prevented, true)
    hook.destroyed()
    assert.equal(windowListeners.keydown, undefined)
  })
})

describe("the list over the canvas, on the desk", () => {
  // The panel's root, its list with the search and People in it, and the
  // strip's All, each taking the focus.
  function desk(showing) {
    const pushed = []
    const focused = []
    const handlers = {}
    const el = (id) => ({focus: () => focused.push(id)})
    const search = el("search")
    const inside = {}
    const list = {...el("list"), querySelector: (s) => (s === 'input[type="search"]' ? search : null), contains: (node) => node === inside}
    const byId = {"aqua-panel-list": list, "aqua-panel-people": el("people"), "aqua-strip-all": el("all")}
    globalThis.document = {activeElement: null, querySelector: () => null, getElementById: (id) => byId[id] ?? null}
    const hook = Object.create(AquaPanelKeys)
    Object.assign(hook, {
      el: {dataset: {showing}, querySelector: () => null},
      pushEvent: (event) => pushed.push(event),
      handleEvent: (event, fn) => (handlers[event] = fn)
    })
    hook.mounted()
    const turn = (to) => ((hook.el.dataset.showing = to), hook.updated())
    return {hook, pushed, focused, inside, turn, serve: (event) => handlers[event]({})}
  }

  afterEach(() => delete globalThis.document)

  test("takes the focus in its search as it comes, gives it to All as it goes, and only a focus it held", () => {
    const d = desk("thread")
    d.turn("list")
    d.turn("list")
    assert.deepEqual(d.focused, ["search"])
    document.activeElement = d.inside
    d.turn("thread")
    assert.deepEqual(d.focused, ["search", "all"])
    d.turn("list")
    document.activeElement = null
    d.turn("thread")
    assert.deepEqual(d.focused, ["search", "all", "search"])
    d.hook.destroyed()
  })

  test("Escape from inside it or the strip leaves it, and closes no panel; elsewhere, or with the list away, it is nothing", () => {
    const within = {closest: (s) => (s === "#aqua-panel-list, #aqua-strip" ? {} : null)}
    const d = desk("list")
    const escape = (target) => windowListeners.keydown({key: "Escape", target, preventDefault() {}})
    escape(OUTSIDE)
    assert.deepEqual(d.pushed, [])
    escape(within)
    assert.deepEqual(d.pushed, ["leave_list"])
    d.hook.el.dataset.showing = "thread"
    escape(within)
    assert.deepEqual(d.pushed, ["leave_list"])
    d.hook.destroyed()
  })

  test("the server's aqua:people gives People the focus", () => {
    const d = desk("list")
    d.serve("aqua:people")
    assert.deepEqual(d.focused, ["people"])
    d.hook.destroyed()
  })
})

describe("the strip of threads", () => {
  // `n` icons of 48 px under `room` px, the first today's, with + and All.
  function strip(n, room, marks = {}) {
    const listeners = {}
    const doc = (globalThis.document = {activeElement: null, getElementById: (id) => (id === "aqua-strip-all" ? all : null)})
    const button = (li = null) => {
      const b = {closest: () => (li?.hidden ? li : null), focus: () => (doc.activeElement = b)}
      return b
    }
    const icons = Array.from({length: n}, (_, i) => {
      const li = {hidden: false, offsetTop: i * 48, offsetHeight: 48, dataset: marks[i] ?? {}}
      li.button = button(li)
      return li
    })
    const start = button()
    const all = {...button(), attributes: {}, toggleAttribute(k, v) { this.attributes[k] = v }, setAttribute(k, v) { this.attributes[k] = v }}
    all.focus = () => (doc.activeElement = all)
    const buttons = () => [...icons.map((li) => li.button), start, all]
    const el = {
      addEventListener: (type, fn) => (listeners[type] = fn),
      contains: (node) => buttons().includes(node),
      querySelector: (s) => (s === "ul" ? {clientHeight: room, children: icons} : all),
      querySelectorAll: buttons
    }
    const hook = Object.assign(Object.create(AquaStrip), {el})
    hook.mounted()
    const press = (key) => listeners.keydown({key, target: doc.activeElement, preventDefault() {}})
    return {hook, icons, start, all, press, doc, shown: () => icons.filter((li) => !li.hidden).length}
  }

  afterEach(() => delete globalThis.document)

  test("shows as many icons as fit whole, today's always, and All says what is among the rest", () => {
    const s = strip(6, 200, {5: {waits: "true"}})
    assert.equal(s.shown(), 4)
    assert.deepEqual(s.all.attributes, {"data-waits": true, "data-new": false, "aria-label": "All your threads, more need you"})
    const fits = strip(4, 192, {3: {waits: "true", new: "true"}})
    assert.equal(fits.shown(), 4)
    assert.deepEqual(fits.all.attributes, {"data-waits": false, "data-new": false, "aria-label": "All your threads"})
    assert.equal(strip(3, 10).shown(), 1)
  })

  test("the arrows, Home and End walk what is shown, + and All among it, and stop at the ends", () => {
    const s = strip(6, 100)
    s.icons[0].button.focus()
    s.press("ArrowUp")
    assert.equal(s.doc.activeElement, s.icons[0].button)
    s.press("ArrowDown")
    assert.equal(s.doc.activeElement, s.icons[1].button)
    s.press("ArrowDown")
    assert.equal(s.doc.activeElement, s.start)
    s.press("End")
    assert.equal(s.doc.activeElement, s.all)
    s.press("Home")
    assert.equal(s.doc.activeElement, s.icons[0].button)
  })

  test("an icon the patch moved keeps the focus, one it took past the foot leaves it to All, and one gone elsewhere stays there", () => {
    const s = strip(3, 144)
    const held = s.icons[2].button
    held.focus()
    s.hook.beforeUpdate()
    s.doc.activeElement = null
    s.hook.updated()
    assert.equal(s.doc.activeElement, held)
    const search = {}
    s.hook.beforeUpdate()
    s.doc.activeElement = search
    s.hook.updated()
    assert.equal(s.doc.activeElement, search)
    held.focus()
    s.hook.beforeUpdate()
    s.doc.activeElement = null
    s.icons[2].offsetTop = 192
    s.hook.updated()
    assert.equal(s.doc.activeElement, s.all)
  })
})

describe("the list in the hand, as the open panel's sheet", () => {
  // The panel's root as the server renders it, showing `showing`, open
  // (the sheet drawn) or closed; the list and the one button, each
  // taking the focus.
  function root({showing, open = true}) {
    const pushed = []
    const sheet = {contains: () => false}
    const focused = []
    const list = {id: "aqua-panel-list", focus: () => focused.push("list")}
    const button = {focus: () => focused.push("button")}
    globalThis.document = {
      activeElement: null,
      querySelector: () => null,
      getElementById: (id) => ({"aqua-panel-list": list, "aqua-panel-button": button})[id] ?? null
    }
    const el = {dataset: {showing}, querySelector: (selector) => (selector === "#aqua-panel-sheet" && open ? sheet : null)}
    const hook = Object.create(AquaPanelKeys)
    Object.assign(hook, {el, pushEvent: (event, payload) => pushed.push({event, payload}), handleEvent() {}})
    hook.mounted()
    return {hook, el, pushed, focused}
  }

  const IN_LIST = {closest: (selector) => (selector === "#aqua-panel-list" ? {} : null)}
  const escape = (event) => windowListeners.keydown({key: "Escape", target: IN_LIST, preventDefault() {}, ...event})

  afterEach(() => delete globalThis.document)

  test("Escape from inside it closes the panel and gives the focus to the one button, unless something inside took it", () => {
    screen(390, 800)
    const r = root({showing: "list"})
    let prevented = false
    escape({defaultPrevented: true})
    escape({isComposing: true})
    escape({target: OUTSIDE})
    assert.deepEqual(r.pushed, [])
    escape({preventDefault: () => (prevented = true)})
    assert.equal(prevented, true)
    assert.deepEqual(r.pushed, [{event: "close", payload: {}}])
    assert.deepEqual(r.focused, ["button"])
    r.hook.destroyed()
  })

  test("Escape in the list is nothing of the panel's on the desk, while the sheet shows the thread, or closed", () => {
    for (const [width, showing, open] of [[1280, "list", true], [390, "thread", true], [390, "list", false]]) {
      screen(width, 800)
      const r = root({showing, open})
      escape({})
      assert.deepEqual(r.pushed, [], `${width} ${showing} ${open}`)
      r.hook.destroyed()
    }
  })

  test("the way back brings it in with the focus, the way back gone with the sheet's header", () => {
    screen(390, 800)
    const r = root({showing: "thread"})
    r.el.dataset.showing = "list"
    r.hook.updated()
    assert.deepEqual(r.focused, ["list"])
    r.hook.updated()
    assert.deepEqual(r.focused, ["list"], "only as it comes in")
    r.hook.destroyed()
  })

  test("Ctrl+J from inside it closes the panel with the focus on the one button", () => {
    screen(390, 800)
    const r = root({showing: "list"})
    globalThis.document.activeElement = IN_LIST
    windowListeners.keydown({ctrlKey: true, altKey: false, shiftKey: false, metaKey: false, key: "j", preventDefault() {}})
    assert.deepEqual(r.pushed, [{event: "toggle", payload: {}}])
    assert.deepEqual(r.focused, ["button"])
    r.hook.destroyed()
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
    const props = {}
    const handlers = {}
    held = [...lines]
    window.matchMedia = (query) => ({matches: reduced && query.includes("reduce")})
    const el = {
      dataset: {...dataset},
      style: {setProperty: (name, value) => (props[name] = value), removeProperty: (name) => delete props[name]},
      querySelectorAll: (selector) =>
        selector === "[data-afloat-chat]" ? held.filter((l) => l.dataset.afloatChat) : held.slice()
    }
    const hook = Object.create(AquaFloat)
    Object.assign(hook, {el, handleEvent: (event, fn) => (handlers[event] = fn)})
    hook.mounted()
    const drawn = () => ({
      x: parseInt(props["--aqua-x"], 10),
      y: parseInt(props["--aqua-y"], 10),
      w: parseInt(props["--aqua-w"], 10),
      h: parseInt(props["--aqua-h"], 10)
    })
    const put = (l) => {
      held.push(l)
      watcher.callback([{type: "childList", target: LIST, addedNodes: [l]}])
    }
    const change = (node, type = "characterData") => watcher.callback([{type, target: node, addedNodes: []}])
    const serve = (event, payload) => handlers[event](payload)
    const placed = () => Object.keys(props).sort()
    return {hook, el, drawn, placed, put, change, serve}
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

  test("on the desk the hook places nothing: the stylesheet stands it where the docked panel stands", () => {
    const button = {getBoundingClientRect: () => ({left: 1200, right: 1240, top: 760, bottom: 790})}
    globalThis.document = {getElementById: (id) => (id === "aqua-panel-button" ? button : null)}
    const f = floating()
    assert.deepEqual(f.placed(), [])
    f.put(line())
    assert.deepEqual(f.placed(), [])
  })

  test("in the hand it stands at the screen's foot, above Aqua's icon", () => {
    screen(390, 800)
    const icon = {getBoundingClientRect: () => ({top: 748, bottom: 792})}
    globalThis.document = {getElementById: (id) => (id === "aqua-panel-button" ? icon : null)}
    assert.deepEqual(floating().drawn(), {x: 0, y: 148, w: 390, h: 600})
  })

  test("a line put stands it again: an icon drawn after it mounted is stood on", () => {
    screen(390, 800)
    let icon = null
    globalThis.document = {getElementById: (id) => (id === "aqua-panel-button" ? icon : null)}
    const f = floating()
    assert.deepEqual(f.drawn(), {x: 0, y: 200, w: 390, h: 600}, "no icon yet: on the screen's foot")
    icon = {getBoundingClientRect: () => ({top: 748, bottom: 792})}
    f.change(line(), "characterData")
    assert.deepEqual(f.drawn(), {x: 0, y: 200, w: 390, h: 600}, "a line changed does not move it")
    f.put(line())
    assert.deepEqual(f.drawn(), {x: 0, y: 148, w: 390, h: 600})
  })
})
