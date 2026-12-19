// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, mock, test} from "node:test"

import {AquaFloat, AquaPanel, AquaPanelKeys, AquaStrip, FLOAT_MS, isToggle} from "../../js/aqua_panel/index.js"
import {desktopKey} from "../../js/hooks/shell_page.js"
import {shownTime} from "../../js/local_time.js"

// A window of `width` by `height`, with no document.
let windowListeners
function screen(width, height) {
  windowListeners = {}
  globalThis.window = {
    innerWidth: width,
    innerHeight: height,
    addEventListener: (type, fn) => (windowListeners[type] = fn),
    removeEventListener: (type) => delete windowListeners[type],
    // The clock of the marks asks these; with no mark it does nothing.
    matchMedia: () => ({matches: false, addEventListener() {}, removeEventListener() {}})
  }
  globalThis.IntersectionObserver = class {
    disconnect() {}
  }
}
beforeEach(() => screen(1280, 800))
afterEach(() => {
  delete globalThis.window
  delete globalThis.IntersectionObserver
})

// The panel as the server renders it: its data attributes, its listeners,
// its message box, and the thread's menu (hidden) with the header's toggle.
function panel(dataset = {}) {
  const listeners = {}
  const box = {focused: false, focus() { this.focused = true }}
  const menu = {hidden: true}
  const toggle = {attributes: {}, focused: false, setAttribute(k, v) { this.attributes[k] = v }, focus() { this.focused = true }}
  // The chat's Insert, its list open or not.
  const insert = {open: false, clicks: 0, focused: false, click() { this.clicks++ }, focus() { this.focused = true }}
  const el = {
    dataset: {...dataset},
    addEventListener: (type, fn) => (listeners[type] = fn),
    querySelector: (selector) =>
      selector === "#aqua-panel-pane-menu" ? menu
        : selector === "[data-aqua-menu-toggle]" ? toggle
        : selector === "#aqua-panel-pane-textarea" ? box
        : selector === '#shared-insert[aria-expanded="true"]' && insert.open ? insert
        : null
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
      el: {addEventListener() {}, querySelectorAll: () => []},
      pushEvent: (event) => pushed.push(event),
      handleEvent() {}
    })
    hook.mounted()
    let prevented = false
    windowListeners.keydown(key({ctrlKey: true, preventDefault: () => (prevented = true)}))
    windowListeners.keydown(key({preventDefault: () => assert.fail("a plain j is the page's")}))
    assert.deepEqual(pushed, ["toggle"])
    assert.equal(prevented, true)
    hook.destroyed()
    assert.equal(windowListeners.keydown, undefined)
    delete globalThis.document
  })
})

// The page with the panel's root showing `showing`: the list with its
// search and People in it, the strip with + and one icon, the open panel's
// sheet unless `open` is false, and the one button, each taking the focus
// as the browser gives it.
describe("the list of threads, before the person", () => {
  function before(about) {
    const {showing} = about
    let {open = true} = about
    const pushed = []
    const handlers = {}
    const heard = {}
    const focused = []
    const parts = {}
    const part = (id, inside = []) =>
      (parts[id] = {
        id,
        contains: (node) => [id, ...inside].includes(node?.id),
        closest: (asked) => (asked.split(", ").some((s) => parts[s.slice(1)]?.contains(parts[id])) ? {} : null),
        focus() {
          focused.push(id)
          doc.activeElement = this
        }
      })
    const doc = {
      body: {},
      activeElement: null,
      addEventListener() {},
      removeEventListener() {},
      querySelector: () => null,
      getElementById: (id) => (id === "aqua-panel-sheet" && !open ? null : parts[id] ?? null)
    }
    globalThis.document = doc
    for (const id of ["search", "aqua-panel-people", "aqua-strip-start", "icon", "message", "aqua-panel-button", "elsewhere"]) part(id)
    const list = part("aqua-panel-list", ["search", "aqua-panel-people"])
    part("aqua-strip", ["aqua-strip-start", "icon", "aqua-panel-button"])
    part("aqua-panel-sheet", ["message"])
    const root = (parts["aqua-panel-root"] = {dataset: {showing}, addEventListener: (type, fn) => (heard[type] = fn), querySelectorAll: () => []})
    list.getClientRects = () => [{}]
    list.querySelector = (selector) => (selector === 'input[type="search"]' ? parts.search : null)
    const hook = Object.assign(Object.create(AquaPanelKeys), {
      el: root,
      pushEvent: (event) => pushed.push(event),
      handleEvent: (event, fn) => (handlers[event] = fn)
    })
    hook.mounted()
    return {
      hook, parts, pushed, focused, doc,
      at: () => doc.activeElement?.id,
      close: () => {
        open = false
        // A focus inside what closes is lost; one on the strip stays.
        if (doc.activeElement?.id !== "aqua-panel-button") doc.activeElement = doc.body
        root.dataset.showing = "thread"
        hook.updated()
      },
      turn: (to) => ((root.dataset.showing = to), hook.updated()),
      serve: (event, payload = {}) => handlers[event](payload),
      // A key pressed where the focus is: the root hears what is pressed
      // inside it, the window all of it.
      key: (key, more = {}) => {
        const event = {key, target: doc.activeElement, preventDefault() { this.defaultPrevented = true }, ...more}
        if (event.target !== parts.elsewhere) heard.keydown(event)
        windowListeners.keydown(event)
        return event.defaultPrevented === true
      }
    }
  }

  afterEach(() => delete globalThis.document)

  test("on the desk its search takes the focus as it comes, and People at the server's word", () => {
    const b = before({showing: "thread"})
    b.turn("list")
    b.hook.updated()
    assert.deepEqual(b.focused, ["search"], "only as it comes in")
    b.serve("aqua:people")
    assert.equal(b.at(), "aqua-panel-people")
    b.hook.destroyed()
    assert.equal(windowListeners.keydown, undefined)
  })

  test("it does not hold the keyboard: a focus that goes elsewhere stays, and a key on the page is the desktop's", () => {
    const b = before({showing: "list"})
    for (const id of ["aqua-panel-sheet", "elsewhere", "aqua-strip-start"]) {
      b.parts[id].focus()
      assert.equal(b.at(), id)
    }
    assert.equal(desktopKey({key: "Escape", target: b.parts.elsewhere}), true)
    for (const id of ["aqua-panel-people", "icon"]) {
      assert.equal(desktopKey({key: "Escape", target: b.parts[id]}), false, id)
    }
    b.hook.destroyed()
  })

  test("Escape inside it leaves it on the desk, and closes the panel in the hand", () => {
    const b = before({showing: "list"})
    b.parts.search.focus()
    assert.equal(b.key("Escape"), true)
    assert.deepEqual(b.pushed, ["leave_list"])
    b.hook.destroyed()
    screen(390, 800)
    const hand = before({showing: "list"})
    hand.parts["aqua-panel-list"].focus()
    assert.equal(hand.key("Escape"), true)
    assert.deepEqual(hand.pushed, ["close"])
    hand.hook.destroyed()
  })

  test("in the hand, closed by Escape, it leaves the focus on the one button", () => {
    screen(390, 800)
    const hand = before({showing: "list"})
    hand.parts["aqua-panel-list"].focus()
    hand.key("Escape")
    hand.close()
    assert.equal(hand.at(), "aqua-panel-button")
    hand.hook.destroyed()
  })

  test("an Escape something else took, pressed outside it, or with the list away, is not its own", () => {
    for (const [about, width, on, more] of [
      [{showing: "list"}, 1280, "search", {defaultPrevented: true}],
      [{showing: "list"}, 1280, "search", {isComposing: true}],
      [{showing: "list"}, 1280, "aqua-strip-start", {}],
      [{showing: "list"}, 390, "aqua-panel-button", {}],
      [{showing: "thread"}, 1280, "search", {}],
      [{showing: "thread"}, 390, "aqua-panel-list", {}]
    ]) {
      screen(width, 800)
      const b = before(about)
      b.doc.activeElement = b.parts[on]
      b.key("Escape", more)
      assert.deepEqual(b.pushed, [], JSON.stringify([about, width, on, more]))
      b.hook.destroyed()
    }
  })

  test("left without a pick, the focus is the button's that opened it", () => {
    for (const to of ["aqua-panel-button", "aqua-strip-start"]) {
      const b = before({showing: "thread"})
      b.turn("list")
      b.turn("thread")
      b.serve("aqua:left", {to})
      assert.equal(b.at(), to)
      b.hook.updated()
      assert.equal(b.at(), to)
      b.hook.destroyed()
    }
  })

  test("at a pick the focus goes from the list to the panel it opened, unless it was moved", () => {
    const b = before({showing: "thread"})
    b.turn("list")
    b.turn("thread")
    assert.equal(b.at(), "aqua-panel-sheet")
    b.parts.message.focus()
    b.hook.updated()
    assert.equal(b.at(), "message", "only as the list goes")
    b.turn("list")
    b.parts.elsewhere.focus()
    b.turn("thread")
    assert.equal(b.at(), "elsewhere")
    b.hook.destroyed()
  })

  test("in the hand the list itself takes the focus as it comes, and a pick gives it to the panel", () => {
    screen(390, 800)
    const b = before({showing: "thread"})
    b.turn("list")
    b.hook.updated()
    assert.deepEqual(b.focused, ["aqua-panel-list"], "only as it comes in")
    b.turn("thread")
    assert.equal(b.at(), "aqua-panel-sheet")
    b.hook.destroyed()
  })

  test("Ctrl+J pressed inside the panel gives the focus back to its button, and from the page leaves it", () => {
    const toggle = {ctrlKey: true, altKey: false, shiftKey: false, metaKey: false}
    const b = before({showing: "thread"})
    b.parts.elsewhere.focus()
    b.key("j", toggle)
    assert.equal(b.at(), "elsewhere")
    b.parts.message.focus()
    b.key("j", toggle)
    assert.equal(b.at(), "aqua-panel-button")
    assert.deepEqual(b.pushed, ["toggle", "toggle"])
    b.hook.destroyed()
  })
})

describe("the strip of threads", () => {
  // `n` icons of 48 px under `room` px, the first today's, with + and the
  // foot's Aqua, Chats and Settings.
  function strip(n, room) {
    const listeners = {}
    const doc = (globalThis.document = {activeElement: null, getElementById: (id) => (id === "aqua-panel-button" ? aqua : null)})
    const button = (li = null) => {
      const b = {closest: () => (li?.hidden ? li : null), focus: () => (doc.activeElement = b)}
      return b
    }
    const icons = Array.from({length: n}, (_, i) => {
      const li = {hidden: false, offsetTop: i * 48, offsetHeight: 48}
      li.button = button(li)
      li.contains = (node) => node === li.button
      return li
    })
    const [start, aqua, chats, settings] = [button(), button(), button(), button()]
    // The door's button stands in the foot, undrawn for a person with no
    // athanor of their own while nothing is shared with them.
    const shared = Object.assign(button(), {getClientRects: () => (shared.drawn ? [{}] : [])})
    const stops = () => [...icons.map((li) => li.button), start, aqua, chats, shared, settings]
    const el = {
      addEventListener: (type, fn) => (listeners[type] = fn),
      contains: (node) => stops().includes(node),
      querySelector: (s) => (s === "ul" ? {clientHeight: room, children: icons} : null),
      querySelectorAll: (s) => (s === "button, a[href]" ? stops() : [])
    }
    const hook = Object.assign(Object.create(AquaStrip), {el})
    hook.mounted()
    const press = (key, more = {}) => {
      const event = {key, target: doc.activeElement, preventDefault() { this.defaultPrevented = true }, ...more}
      listeners.keydown(event)
      return event.defaultPrevented === true
    }
    const resize = (to) => ((room = to), hook.fit())
    return {hook, icons, start, aqua, chats, shared, settings, press, doc, resize, shown: () => icons.filter((li) => !li.hidden).length}
  }

  afterEach(() => delete globalThis.document)

  test("shows as many icons as fit whole, today's always", () => {
    assert.equal(strip(6, 200).shown(), 4)
    assert.equal(strip(4, 192).shown(), 4)
    assert.equal(strip(3, 10).shown(), 1)
    const s = strip(6, 100)
    assert.equal(s.shown(), 2)
    s.resize(300)
    assert.equal(s.shown(), 6)
  })

  test("the arrows, Home and End walk what is shown, + and the foot among it, and stop at the ends", () => {
    const s = strip(6, 100)
    s.icons[0].button.focus()
    s.press("ArrowUp")
    assert.equal(s.doc.activeElement, s.icons[0].button)
    s.press("ArrowDown")
    assert.equal(s.doc.activeElement, s.icons[1].button)
    s.press("ArrowDown")
    assert.equal(s.doc.activeElement, s.start)
    s.press("ArrowDown")
    assert.equal(s.doc.activeElement, s.aqua)
    assert.equal(s.press("End"), true)
    assert.equal(s.doc.activeElement, s.settings)
    s.press("ArrowDown")
    assert.equal(s.doc.activeElement, s.settings)
    s.press("Home")
    assert.equal(s.doc.activeElement, s.icons[0].button)
    assert.equal(s.press("ArrowDown", {shiftKey: true}), false)
    assert.equal(s.press("a"), false)
    assert.equal(s.doc.activeElement, s.icons[0].button)
  })

  test("the arrows pass a button that is not drawn, and stop on it once it is", () => {
    const s = strip(2, 200)
    s.chats.focus()
    s.press("ArrowDown")
    assert.equal(s.doc.activeElement, s.settings)
    s.press("ArrowUp")
    assert.equal(s.doc.activeElement, s.chats)
    s.shared.drawn = true
    s.press("ArrowDown")
    assert.equal(s.doc.activeElement, s.shared)
  })

  test("an icon the patch moved keeps the focus, one it took past the foot leaves it to Aqua's button, and one gone elsewhere stays there, as when a resize hides it", () => {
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
    assert.equal(s.doc.activeElement, s.aqua)
    const short = strip(3, 144)
    short.icons[2].button.focus()
    short.resize(100)
    assert.equal(short.doc.activeElement, short.aqua)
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
