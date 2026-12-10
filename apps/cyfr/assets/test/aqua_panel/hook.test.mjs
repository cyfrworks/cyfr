// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, test} from "node:test"

import {AquaPanel, AquaPanelKeys, isToggle} from "../../js/aqua_panel/index.js"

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
  const el = {
    dataset: {docked: "false", ...dataset},
    style: {setProperty: (name, value) => (props[name] = value)},
    addEventListener: (type, fn) => (listeners[type] = fn),
    querySelector: (selector) =>
      selector === "#aqua-panel-pane-menu" ? menu : selector === "[data-aqua-menu-toggle]" ? toggle : null,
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
  const fire = (type, event) => listeners[type]({pointerId: 1, button: 0, preventDefault() {}, type, ...event})
  const serve = (event, payload = {}) => handlers[event](payload)
  return {el, hook, pushed, drawn, fire, serve, menu, toggle, captured: () => captured}
}

const TOGGLE = {closest: (selector) => (selector.includes("[data-aqua-menu-toggle]") ? {} : null)}
const IN_MENU = {closest: (selector) => (selector.includes("#aqua-panel-pane-menu") ? {} : null)}
const OUTSIDE = {closest: () => null}

// What a press lands on: an element inside the panel that answers
// `closest` for the selectors it matches.
function target(...matches) {
  return {closest: (selector) => (selector.split(", ").some((s) => matches.includes(s)) ? {dataset: {}} : null)}
}

function edge(which) {
  const box = {dataset: {aquaEdge: which}}
  return {closest: (selector) => (selector === "[data-aqua-edge]" || selector.includes("[data-aqua-edge]") ? box : null)}
}

const GRIP = target("[data-aqua-grip]")
const HANDLE = target("[data-aqua-handle]")

function gesture(p, on, from, to, end = "pointerup") {
  p.fire("pointerdown", {target: on, clientX: from[0], clientY: from[1]})
  p.fire("pointermove", {clientX: to[0], clientY: to[1]})
  p.fire(end, {clientX: to[0], clientY: to[1]})
}

describe("on the desk", () => {
  test("opens where the server kept it, brought inside the viewport", () => {
    assert.deepEqual(panel({x: "100", y: "100", w: "400", h: "500"}).drawn(), {x: 100, y: 100, w: 400, h: 500})
    assert.deepEqual(panel({x: "5000", y: "5000", w: "400", h: "500"}).drawn(), {x: 880, y: 300, w: 400, h: 500})
  })

  test("a header drag moves it under pointer capture and sends the settled placement once", () => {
    const p = panel({x: "100", y: "100", w: "400", h: "500"})
    p.fire("pointerdown", {target: GRIP, clientX: 200, clientY: 120})
    assert.equal(p.captured(), 1)
    // The value the stylesheet shows the shield over every frame for.
    assert.equal(p.el.dataset.aquaMoving, "drag")
    p.fire("pointermove", {clientX: 260, clientY: 150})
    assert.deepEqual(p.drawn(), {x: 160, y: 130, w: 400, h: 500})
    assert.deepEqual(p.pushed, [], "nothing is sent mid-drag")
    p.fire("pointerup", {clientX: 300, clientY: 160})
    assert.equal(p.captured(), null)
    assert.equal(p.el.dataset.aquaMoving, undefined)
    assert.deepEqual(p.pushed, [{event: "place", payload: {x: 200, y: 140, w: 400, h: 500, vw: 1280, vh: 800}}])
  })

  test("a press on a header control is not a drag", () => {
    const p = panel({x: "100", y: "100", w: "400", h: "500"})
    gesture(p, target("[data-aqua-grip]", "button"), [200, 120], [260, 150])
    assert.deepEqual(p.drawn(), {x: 100, y: 100, w: 400, h: 500})
    assert.deepEqual(p.pushed, [])
  })

  test("an edge resizes it, and a resize below the minimum stops there", () => {
    const p = panel({x: "100", y: "100", w: "400", h: "500"})
    p.fire("pointerdown", {target: edge("se"), clientX: 500, clientY: 600})
    assert.equal(p.el.dataset.aquaMoving, "resize-se")
    p.fire("pointermove", {clientX: 300, clientY: 300})
    p.fire("pointerup", {clientX: 300, clientY: 300})
    assert.deepEqual(p.pushed, [{event: "place", payload: {x: 100, y: 100, w: 300, h: 360, vw: 1280, vh: 800}}])
  })

  test("a cancelled gesture puts the panel back and sends nothing", () => {
    const p = panel({x: "100", y: "100", w: "400", h: "500"})
    gesture(p, GRIP, [200, 120], [400, 400], "pointercancel")
    assert.deepEqual(p.drawn(), {x: 100, y: 100, w: 400, h: 500})
    assert.deepEqual(p.pushed, [])
  })

  test("docked, it stands against the right edge and sizes from its left edge alone", () => {
    const p = panel({x: "100", y: "100", w: "400", h: "500", docked: "true"})
    assert.deepEqual(p.drawn(), {x: 880, y: 0, w: 400, h: 800})
    gesture(p, GRIP, [900, 10], [500, 300])
    gesture(p, edge("n"), [1000, 0], [1000, 300])
    assert.deepEqual(p.pushed, [], "no drag and no other edge while docked")
    gesture(p, edge("w"), [880, 300], [780, 300])
    assert.deepEqual(p.drawn(), {x: 780, y: 0, w: 500, h: 800})
    assert.deepEqual(p.pushed, [{event: "place", payload: {x: 100, y: 100, w: 500, h: 500, vw: 1280, vh: 800}}])
  })

  test("undocked by the server, it floats where it was kept", () => {
    const p = panel({x: "100", y: "100", w: "400", h: "500", docked: "true"})
    p.el.dataset.docked = "false"
    p.hook.updated()
    assert.deepEqual(p.drawn(), {x: 100, y: 100, w: 400, h: 500})
  })

  test("docked, the page's root carries its width, which the page ends before; floating, " +
    "in the hand and closed, it carries none", () => {
    const root = {}
    globalThis.document = {
      documentElement: {style: {setProperty: (k, v) => (root[k] = v), removeProperty: (k) => delete root[k]}},
      getElementById: () => null,
      addEventListener() {},
      removeEventListener() {}
    }
    try {
      const p = panel({x: "100", y: "100", w: "400", h: "500", docked: "true"})
      assert.deepEqual(root, {"--aqua-pinned": "400px"})
      gesture(p, edge("w"), [880, 300], [780, 300])
      assert.deepEqual(root, {"--aqua-pinned": "500px"})

      p.el.dataset.docked = "false"
      p.hook.updated()
      assert.deepEqual(root, {})

      p.el.dataset.docked = "true"
      p.hook.updated()
      assert.deepEqual(root, {"--aqua-pinned": "500px"})
      window.innerWidth = 390
      windowListeners.resize()
      assert.deepEqual(root, {})
      window.innerWidth = 1280
      windowListeners.resize()
      assert.deepEqual(root, {"--aqua-pinned": "500px"})

      p.hook.destroyed()
      assert.deepEqual(root, {})
    } finally {
      delete globalThis.document
    }
  })

  test("docked, it leaves the page the desk's narrowest width after the list's column: a drag " +
    "stops there, and a window with no room for its least width beside the page shows it floating", () => {
    screen(1600, 800)
    const root = {}
    // The list of threads stands at the screen's left edge, 240 pixels wide.
    const LIST = 240
    const list = {getBoundingClientRect: () => ({left: 0, right: LIST, top: 48, bottom: 800})}
    globalThis.document = {
      documentElement: {style: {setProperty: (k, v) => (root[k] = v), removeProperty: (k) => delete root[k]}},
      getElementById: (id) => (id === "aqua-panel-list" ? list : null),
      addEventListener() {},
      removeEventListener() {}
    }
    try {
      const p = panel({x: "400", y: "100", w: "400", h: "500", docked: "true"})
      assert.deepEqual(p.drawn(), {x: 1200, y: 0, w: 400, h: 800})
      gesture(p, edge("w"), [1200, 300], [0, 300])
      // The page keeps 768 pixels after the list's column.
      assert.deepEqual(p.drawn(), {x: LIST + 768, y: 0, w: 592, h: 800})
      assert.deepEqual(root, {"--aqua-pinned": "592px"})
      assert.equal(p.el.dataset.aquaPinned, "true")

      assert.deepEqual(p.pushed, [{event: "place", payload: {x: 400, y: 100, w: 592, h: 500, vw: 1600, vh: 800}}])

      // Narrowed under it past the room for its least width: it floats.
      window.innerWidth = LIST + 768 + 299
      windowListeners.resize()
      assert.deepEqual(p.drawn(), {x: 400, y: 100, w: 592, h: 500})
      assert.deepEqual(root, {})
      assert.equal(p.el.dataset.aquaPinned, undefined)

      // Widened to that room: docked again, as wide as the room.
      window.innerWidth = LIST + 768 + 300
      windowListeners.resize()
      assert.deepEqual(p.drawn(), {x: LIST + 768, y: 0, w: 300, h: 800})
      assert.deepEqual(root, {"--aqua-pinned": "300px"})

      // Floating, it stays out of the list's column.
      p.el.dataset.docked = "false"
      p.hook.updated()
      gesture(p, GRIP, [500, 120], [0, 120])
      assert.equal(p.drawn().x, LIST)
    } finally {
      delete globalThis.document
    }
  })

  test("floating, it is see-through while the pointer and the focus are outside it, and solid " +
    "with either on it; pinned or in the hand it is never see-through", () => {
    const p = panel({x: "100", y: "100", w: "400", h: "500"})
    const inside = {}
    p.el.contains = (node) => node === inside
    assert.equal(p.el.dataset.aquaIdle, "true")

    p.fire("pointerenter")
    assert.equal(p.el.dataset.aquaIdle, undefined)
    p.fire("focusin")
    p.fire("pointerleave")
    assert.equal(p.el.dataset.aquaIdle, undefined, "the focus inside keeps it solid")
    p.fire("focusout", {relatedTarget: inside})
    assert.equal(p.el.dataset.aquaIdle, undefined, "the focus moved inside it")
    p.fire("focusout", {relatedTarget: null})
    assert.equal(p.el.dataset.aquaIdle, "true")

    p.el.dataset.docked = "true"
    p.hook.updated()
    assert.equal(p.el.dataset.aquaIdle, undefined, "pinned")

    p.el.dataset.docked = "false"
    window.innerWidth = 390
    windowListeners.resize()
    assert.equal(p.el.dataset.aquaIdle, undefined, "in the hand")
  })

  test("a smaller window brings it inside", () => {
    const p = panel({x: "800", y: "200", w: "400", h: "500"})
    window.innerWidth = 1000
    window.innerHeight = 600
    windowListeners.resize()
    assert.deepEqual(p.drawn(), {x: 600, y: 100, w: 400, h: 500})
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

describe("an interrupted gesture", () => {
  const KEPT = {x: "100", y: "100", w: "400", h: "500"}

  // A drag under way, 60 by 30 from where it started.
  function dragging() {
    const p = panel(KEPT)
    p.fire("pointerdown", {target: GRIP, clientX: 200, clientY: 120})
    p.fire("pointermove", {clientX: 260, clientY: 150})
    assert.equal(p.el.dataset.aquaMoving, "drag")
    assert.deepEqual(p.drawn(), {x: 160, y: 130, w: 400, h: 500})
    return p
  }

  // The shield is down, the panel back where it was, nothing sent, and the
  // next drag settles and is sent.
  function recovered(p) {
    assert.equal(p.el.dataset.aquaMoving, undefined)
    assert.equal(p.captured(), null)
    assert.deepEqual(p.drawn(), {x: 100, y: 100, w: 400, h: 500})
    assert.deepEqual(p.pushed, [])
    p.fire("pointerdown", {target: GRIP, pointerId: 2, clientX: 150, clientY: 120})
    p.fire("pointermove", {pointerId: 2, clientX: 200, clientY: 170})
    p.fire("pointerup", {pointerId: 2, clientX: 200, clientY: 170})
    assert.deepEqual(p.pushed, [{event: "place", payload: {x: 150, y: 150, w: 400, h: 500, vw: 1280, vh: 800}}])
  }

  for (const [name, interrupt] of [
    ["is cancelled", (p) => p.fire("pointercancel", {})],
    ["loses its capture", (p) => p.fire("lostpointercapture", {})],
    ["loses the window's focus", () => windowListeners.blur()],
    ["has its socket drop", (p) => p.hook.disconnected()]
  ]) {
    test(`ends when it ${name}`, () => {
      const p = dragging()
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
      const p = dragging()
      onVisibility()
      assert.equal(p.el.dataset.aquaMoving, "drag", "visible again is no interruption")
      globalThis.document.visibilityState = "hidden"
      onVisibility()
      recovered(p)
    } finally {
      delete globalThis.document
    }
  })

  test("a cancel of another pointer leaves it running", () => {
    const p = dragging()
    p.fire("pointercancel", {pointerId: 9})
    assert.equal(p.el.dataset.aquaMoving, "drag")
  })

  test("a release anywhere, outside the window included, settles it", () => {
    const p = dragging()
    windowListeners.pointerup({pointerId: 1, clientX: 300, clientY: 160})
    assert.equal(p.el.dataset.aquaMoving, undefined)
    assert.deepEqual(p.pushed, [{event: "place", payload: {x: 200, y: 140, w: 400, h: 500, vw: 1280, vh: 800}}])
    assert.equal(windowListeners.pointerup, undefined, "the release listener goes with the gesture")
  })

  test("a pull in the hand ends at its level", () => {
    screen(390, 800)
    const p = panel()
    p.fire("pointerdown", {target: HANDLE, clientX: 195, clientY: 205})
    p.fire("pointermove", {clientX: 195, clientY: 60})
    windowListeners.blur()
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 390, h: 600})
    assert.deepEqual(p.pushed, [])
  })
})

describe("in the hand", () => {
  beforeEach(() => screen(390, 800))

  test("a sheet at three-quarters height from the bottom, with no drag or edge", () => {
    const p = panel({x: "100", y: "100", w: "400", h: "500", docked: "true"})
    assert.deepEqual(p.drawn(), {x: 0, y: 200, w: 390, h: 600})
    gesture(p, GRIP, [200, 220], [100, 100])
    gesture(p, edge("se"), [380, 790], [200, 500])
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

describe("the server's aqua:list", () => {
  function keys() {
    const pushed = []
    const handlers = {}
    const hook = Object.create(AquaPanelKeys)
    Object.assign(hook, {
      el: {querySelector: () => null},
      pushEvent: (event, payload) => pushed.push({event, payload}),
      handleEvent: (event, fn) => (handlers[event] = fn)
    })
    hook.mounted()
    return {hook, pushed, serve: () => handlers["aqua:list"]({})}
  }

  // The list's search, inside the list.
  function listed() {
    const search = {focused: false, focus() { this.focused = true }}
    const list = {querySelector: (selector) => (selector === 'input[type="search"]' ? search : null)}
    globalThis.document = {getElementById: (id) => (id === "aqua-panel-list" ? list : null)}
    return search
  }

  afterEach(() => delete globalThis.document)

  test("in the hand sends back, so the sheet shows the list", () => {
    screen(390, 800)
    const search = listed()
    const k = keys()
    k.serve()
    assert.deepEqual(k.pushed, [{event: "back", payload: {}}])
    assert.equal(search.focused, false)
    k.hook.destroyed()
  })

  test("on the desk puts the focus in the list's search and sends nothing", () => {
    const search = listed()
    const k = keys()
    k.serve()
    assert.deepEqual(k.pushed, [])
    assert.equal(search.focused, true)
    k.hook.destroyed()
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

  test("the way back brings it in with the focus, the way back gone with the sheet's header; on the desk the focus stays", () => {
    screen(390, 800)
    const r = root({showing: "thread"})
    r.el.dataset.showing = "list"
    r.hook.updated()
    assert.deepEqual(r.focused, ["list"])
    r.hook.updated()
    assert.deepEqual(r.focused, ["list"], "only as it comes in")
    r.hook.destroyed()

    screen(1280, 800)
    const desk = root({showing: "thread"})
    desk.el.dataset.showing = "list"
    desk.hook.updated()
    assert.deepEqual(desk.focused, [])
    desk.hook.destroyed()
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
