// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, mock, test} from "node:test"

import {AquaFloat, AquaPanel, AquaPanelKeys, FLOAT_MS, isToggle} from "../../js/aqua_panel/index.js"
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
  const el = {
    dataset: {...dataset},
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

  test("it takes no room from the page: the page's root carries nothing, a panel once kept " +
    "docked included, which stands where it was kept and sizes from any edge", () => {
    const root = {}
    globalThis.document = {
      documentElement: {style: {setProperty: (k, v) => (root[k] = v), removeProperty: (k) => delete root[k]}},
      getElementById: () => null,
      addEventListener() {},
      removeEventListener() {}
    }
    try {
      const p = panel({x: "100", y: "100", w: "400", h: "500", docked: "true"})
      assert.deepEqual(p.drawn(), {x: 100, y: 100, w: 400, h: 500})
      gesture(p, edge("n"), [300, 100], [300, 50])
      assert.deepEqual(p.drawn(), {x: 100, y: 50, w: 400, h: 550})
      window.innerWidth = 1600
      windowListeners.resize()
      p.hook.destroyed()
      assert.deepEqual(root, {})
    } finally {
      delete globalThis.document
    }
  })

  test("it stays out of the list's column: a drag stops at the column's right edge", () => {
    screen(1600, 800)
    // The list of threads stands at the screen's left edge, 240 pixels wide.
    const LIST = 240
    const list = {getBoundingClientRect: () => ({left: 0, right: LIST, top: 48, bottom: 800})}
    globalThis.document = {
      getElementById: (id) => (id === "aqua-panel-list" ? list : null),
      addEventListener() {},
      removeEventListener() {}
    }
    try {
      const p = panel({x: "400", y: "100", w: "400", h: "500"})
      gesture(p, GRIP, [500, 120], [0, 120])
      assert.equal(p.drawn().x, LIST)
    } finally {
      delete globalThis.document
    }
  })

  test("on the desk, it is see-through while the pointer and the focus are outside it, and solid " +
    "with either on it; in the hand it is never see-through", () => {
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
    const p = panel({x: "100", y: "100", w: "400", h: "500"})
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
      style: {setProperty: (name, value) => (props[name] = value)},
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
    return {hook, el, drawn, put, change, serve}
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

  test("on the desk it stands where the panel opens: where it was kept, or above the button", () => {
    assert.deepEqual(floating({x: "100", y: "100", w: "400", h: "500"}).drawn(), {x: 100, y: 100, w: 400, h: 500})
    const button = {getBoundingClientRect: () => ({left: 1200, right: 1240, top: 760, bottom: 790})}
    globalThis.document = {getElementById: (id) => (id === "aqua-panel-button" ? button : null)}
    assert.deepEqual(floating().drawn(), {x: 860, y: 232, w: 380, h: 520})
  })

  test("in the hand it stands at the screen's foot, above the shelf", () => {
    screen(390, 800)
    const shelf = {getBoundingClientRect: () => ({top: 748, bottom: 800})}
    globalThis.document = {getElementById: (id) => (id === "canvas-shelf" ? shelf : null)}
    assert.deepEqual(floating({x: "100", y: "100", w: "400", h: "500"}).drawn(), {x: 0, y: 148, w: 390, h: 600})
  })

  test("a line put stands it again: a shelf drawn after it mounted is stood on", () => {
    screen(390, 800)
    let shelf = null
    globalThis.document = {getElementById: (id) => (id === "canvas-shelf" ? shelf : null)}
    const f = floating()
    assert.deepEqual(f.drawn(), {x: 0, y: 200, w: 390, h: 600}, "no shelf yet: on the screen's foot")
    shelf = {getBoundingClientRect: () => ({top: 748, bottom: 800})}
    f.change(line(), "characterData")
    assert.deepEqual(f.drawn(), {x: 0, y: 200, w: 390, h: 600}, "a line changed does not move it")
    f.put(line())
    assert.deepEqual(f.drawn(), {x: 0, y: 148, w: 390, h: 600})
  })
})
