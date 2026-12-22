// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, mock, test} from "node:test"

import SystemLayer, {LocalTimes, awayKey, clearAllMarked, countdown, countdowns, clearForms, clearMarked, hop, localTimes, markForm, openTab, resubmit, takeFragment} from "../../js/system_layer/index.js"
import {HOLD_MS} from "../../js/system_layer/state.js"
import {shownTime} from "../../js/local_time.js"

// A document with a frame in fullscreen and pointer lock. Every call the
// hook makes on it, and on the dialog, is recorded in `calls`, in order.
// The fullscreen exit settles only when the test says so (`settle`).
function fakeDocument(calls) {
  const doc = new EventTarget()
  const frame = {name: "frame", focus: () => (doc.activeElement = frame)}
  let settle

  Object.assign(doc, {
    frame,
    activeElement: frame,
    fullscreenElement: frame,
    pointerLockElement: frame,
    exitPointerLock() {
      calls.push("exitPointerLock")
      doc.pointerLockElement = null
    },
    exitFullscreen() {
      calls.push("exitFullscreen")
      return new Promise((resolve) => {
        settle = () => {
          doc.fullscreenElement = null
          resolve()
        }
      })
    },
    settle: () => settle()
  })

  return doc
}

// A control of the prompt: its attributes as the hold writes them, and no
// `style`, which it never does.
function control(doc, name, attrs = {}) {
  const attributes = new Map()
  const element = {
    name,
    tabIndex: 0,
    disabled: false,
    type: "button",
    attributes,
    setAttribute: (attr, value) => attributes.set(attr, String(value)),
    removeAttribute: (attr) => attributes.delete(attr),
    getAttribute: (attr) => (attributes.has(attr) ? attributes.get(attr) : null),
    ...attrs,
    focus() {
      doc.activeElement = element
    }
  }
  return element
}

function fakeDialog(doc, calls, controls) {
  const dialog = new EventTarget()
  const now = () => ({fullscreen: doc.fullscreenElement, pointerLock: doc.pointerLockElement})
  Object.assign(dialog, {
    open: false,
    showModal() {
      calls.push({showModal: now()})
      dialog.open = true
    },
    close() {
      calls.push("close")
      dialog.open = false
    },
    // The prompt's controls; no time to show in local time, and a question's
    // countdown only when a test draws one.
    countdown: null,
    querySelectorAll: (selector) =>
      selector === "time[data-countdown]"
        ? (dialog.countdown ? [dialog.countdown] : [])
        : selector.startsWith("time[") ? [] : selector === "button, a[href]" ? controls.filter((c) => c.type === "button") : controls,
    // The element the prompt marks for its first focus, if any.
    marked: null,
    querySelector: (selector) =>
      selector === "[data-focus-first]" ? dialog.marked : selector === "time[data-countdown]" ? dialog.countdown : null
  })
  return dialog
}

let doc, calls, dialog, controls, hook, pushed, win, storage

// The tab's session storage, a fresh one for each test in place of the
// runtime's own.
const tabStorage = Object.getOwnPropertyDescriptor(globalThis, "sessionStorage")

function fakeStorage() {
  const items = new Map()
  return {
    getItem: (key) => (items.has(key) ? items.get(key) : null),
    setItem: (key, value) => items.set(key, String(value)),
    removeItem: (key) => items.delete(key)
  }
}

beforeEach(() => {
  storage = fakeStorage()
  Object.defineProperty(globalThis, "sessionStorage", {value: storage, configurable: true, writable: true})
  calls = []
  pushed = []
  doc = fakeDocument(calls)
  globalThis.document = doc
  // The window's own events, as the top bar's press dispatches them.
  win = new EventTarget()
  globalThis.addEventListener = win.addEventListener.bind(win)
  globalThis.removeEventListener = win.removeEventListener.bind(win)
  controls = [
    control(doc, "prompt_id", {type: "hidden"}),
    control(doc, "secret", {type: "password"}),
    control(doc, "dismiss"),
    control(doc, "confirm")
  ]
  dialog = fakeDialog(doc, calls, controls)
})

afterEach(() => {
  hook?.destroyed()
  hook = null
  delete globalThis.document
  delete globalThis.addEventListener
  delete globalThis.removeEventListener
  if (tabStorage) Object.defineProperty(globalThis, "sessionStorage", tabStorage)
  else delete globalThis.sessionStorage
})

// The frames' moment to see a fullscreen exit, taken at once here; the
// frame tests below hold it open.
const seenAtOnce = () => Promise.resolve()

function mount(dataset, own = {}) {
  const el = {dataset, querySelector: () => dialog}
  hook = Object.assign(Object.create(SystemLayer), {
    el,
    framesSee: seenAtOnce,
    pushEventTo(target, event, payload) {
      pushed.push({target, event, payload})
    },
    ...own
  })
  hook.mounted()
  return hook
}

const flush = () => new Promise((resolve) => setImmediate(resolve))

const openPrompt = (id = "p1") => ({open: "true", promptId: id})

async function shown(dataset = openPrompt()) {
  mount(dataset)
  doc.settle()
  await flush()
}

// A card that opened between two letters took the rest of a message, and
// the Enter that would have sent it, from the box it was typed in.
describe("a prompt that comes while the person types in the page", () => {
  const TYPING_MS = 1000
  const box = {name: "message"}
  const type = (inputType = "insertText") => {
    doc.activeElement = box
    const event = Object.assign(new Event("input"), {inputType})
    Object.defineProperty(event, "target", {value: box})
    doc.dispatchEvent(event)
  }
  const comes = async () => {
    hook.el.dataset = openPrompt()
    hook.updated()
    await flush()
  }
  let now

  beforeEach(() => {
    Object.assign(doc, {fullscreenElement: null, pointerLockElement: null})
    now = 0
    mock.timers.enable({apis: ["setTimeout"]})
    mount({open: "false"}, {clock: () => now})
  })
  afterEach(() => mock.timers.reset())
  const pass = async (ms) => {
    now += ms
    mock.timers.tick(ms)
    await flush()
  }

  test("waits for the pause after the last letter, however long the typing goes on", async () => {
    type()
    await comes()
    for (let i = 0; i < 5; i++) {
      await pass(TYPING_MS - 1)
      assert.deepEqual([dialog.open, doc.activeElement], [false, box])
      type()
    }
    await pass(TYPING_MS)
    assert.equal(dialog.open, true)
  })

  test("comes at once when the form was sent", async () => {
    type()
    doc.dispatchEvent(new Event("submit"))
    await comes()
    assert.equal(dialog.open, true)
  })

  test("comes at once when the person has left the field", async () => {
    type()
    doc.activeElement = null
    await comes()
    assert.equal(dialog.open, true)
  })

  test("comes at once after a pick from a list, which is no typing", async () => {
    type(null)
    await comes()
    assert.equal(dialog.open, true)
  })

  test("one answered elsewhere while it waited never shows", async () => {
    type()
    await comes()
    hook.el.dataset = {open: "false"}
    hook.updated()
    await pass(TYPING_MS)
    assert.equal(dialog.open, false)
  })
})

// Walk 20, D31: a share's sheet and the page's card of the same record both
// stood on the screen, each with its own Confirm.
describe("one record drawn by two layers of a page", () => {
  let layer
  const asking = (dataset) => {
    const own = fakeDialog(doc, [], [])
    const el = {id: "asking", dataset, querySelector: () => own}
    layer = Object.assign(Object.create(SystemLayer), {el, framesSee: seenAtOnce, pushEventTo() {}})
    layer.mounted()
    return {el, own}
  }
  const listening = {open: "true", promptId: "confirmation:r1", record: "r1", listens: "true"}
  const away = () => pushed.filter(({event}) => event === "put_away").map(({payload}) => payload)

  beforeEach(() => Object.assign(doc, {fullscreenElement: null, pointerLockElement: null}))
  afterEach(() => layer.destroyed())

  test("the listening layer, drawing it second, shows nothing and puts its own away", async () => {
    const {own} = asking({open: "true", promptId: "share-1", record: "r1"})
    mount({...listening})
    await flush()
    assert.deepEqual([own.open, dialog.open], [true, false])
    assert.deepEqual(away(), [{id: "confirmation:r1"}])
  })

  test("the listening layer, drawing it first, gives way as the asking one draws it", async () => {
    const {el, own} = asking({open: "true", promptId: "share-1"})
    mount({...listening})
    await flush()
    assert.equal(dialog.open, true)
    el.dataset.record = "r1"
    layer.updated()
    assert.deepEqual([own.open, dialog.open], [true, false])
    assert.deepEqual(away(), [{id: "confirmation:r1"}])
  })

  test("a record the asking layer keeps put away is not drawn by the listening one", async () => {
    asking({open: "false", away: "r0 r1"})
    mount({...listening})
    await flush()
    assert.equal(dialog.open, false)
  })

  test("another record, or one no other layer of the page asked about, shows", async () => {
    asking({open: "true", promptId: "share-1", record: "r2"})
    mount({...listening})
    await flush()
    assert.equal(dialog.open, true)
    assert.deepEqual(away(), [])
  })
})

describe("showing a prompt", () => {
  test("pointer lock and fullscreen are left before the prompt shows", async () => {
    mount(openPrompt())

    assert.deepEqual(calls, ["exitPointerLock", "exitFullscreen"])
    assert.equal(dialog.open, false, "shown before the fullscreen exit settled")

    doc.settle()
    await flush()

    assert.deepEqual(calls, [
      "exitPointerLock",
      "exitFullscreen",
      {showModal: {fullscreen: null, pointerLock: null}}
    ])
    assert.equal(dialog.open, true)
  })

  test("a document that is not fullscreen shows the prompt without an exit", async () => {
    doc.fullscreenElement = null
    doc.pointerLockElement = null
    mount(openPrompt())
    await flush()

    assert.deepEqual(calls, [{showModal: {fullscreen: null, pointerLock: null}}])
  })

  test("a frame that takes fullscreen again while the prompt shows is made to leave it", async () => {
    await shown()
    calls.length = 0

    doc.fullscreenElement = doc.frame
    doc.dispatchEvent(new Event("fullscreenchange"))
    assert.deepEqual(calls, ["close", "exitFullscreen"])

    doc.settle()
    await flush()
    assert.deepEqual(calls.at(-1), {showModal: {fullscreen: null, pointerLock: null}})
  })
})

describe("focus", () => {
  test("focus moves to the prompt's first control, skipping hidden inputs", async () => {
    await shown()
    assert.equal(doc.activeElement.name, "secret")
  })

  test("a prompt that marks where its focus starts, as a question's card marks its heading, takes it there", async () => {
    dialog.marked = control(doc, "heading", {tabIndex: -1})
    await shown()
    assert.equal(doc.activeElement.name, "heading")

    // Tab from the heading enters the prompt's controls at the first.
    hook.onKeydown({key: "Tab", shiftKey: false, preventDefault: () => {}})
    assert.equal(doc.activeElement.name, "secret")
  })

  const tab = (shiftKey) => {
    let prevented = false
    hook.onKeydown({key: "Tab", shiftKey, preventDefault: () => (prevented = true)})
    return prevented
  }

  test("Tab and Shift+Tab wrap inside the prompt", async () => {
    await shown()

    doc.activeElement = controls[3]
    assert.equal(tab(false), true)
    assert.equal(doc.activeElement.name, "secret")

    assert.equal(tab(true), true)
    assert.equal(doc.activeElement.name, "confirm")

    doc.activeElement = doc.frame
    tab(false)
    assert.equal(doc.activeElement.name, "secret", "focus outside the prompt is brought back in")
  })

  test("a question's Details is a stop, and what it holds is one only while it is open", async () => {
    const details = {open: false, querySelector: (selector) => (selector === ":scope > summary" ? summary : null)}
    const inside = () => (details.open ? null : details)
    const summary = control(doc, "details", {closest: inside, contains: (element) => element === summary})
    const block = control(doc, "block", {closest: inside})
    controls.splice(0, controls.length, control(doc, "close"), summary, block, control(doc, "never"))
    const asked = []
    const all = dialog.querySelectorAll
    dialog.querySelectorAll = (selector) => (asked.push(selector), all(selector))
    await shown()

    doc.activeElement = summary
    tab(false)
    assert.equal(doc.activeElement.name, "never", "a closed Details' operation is no stop")
    assert.ok(asked.some((selector) => selector.split(", ").includes("summary")), "a summary is asked for as a stop")

    details.open = true
    doc.activeElement = summary
    tab(false)
    assert.equal(doc.activeElement.name, "block", "an open Details' operation is the next stop")
  })

  test("focus returns to where it was when the prompt closes", async () => {
    await shown()
    assert.notEqual(doc.activeElement, doc.frame)

    hook.el.dataset = {open: "false", promptId: ""}
    hook.updated()

    assert.equal(dialog.open, false)
    assert.equal(doc.activeElement, doc.frame)
  })
})

describe("Escape", () => {
  test("puts a prompt away, naming the prompt it was drawn for", async () => {
    await shown(openPrompt("p7"))

    const cancel = new Event("cancel", {cancelable: true})
    dialog.dispatchEvent(cancel)

    assert.equal(cancel.defaultPrevented, true, "the browser does not close it; the server does")
    assert.deepEqual(pushed, [{target: hook.el, event: "put_away", payload: {id: "p7"}}])
  })

  test("a prompt the browser closed anyway is shown again", async () => {
    await shown()
    dialog.open = false
    dialog.dispatchEvent(new Event("close"))
    await flush()

    assert.equal(dialog.open, true)
  })
})

describe("the top bar's count", () => {
  test("its press brings back what this layer put away, while the layer is on the page", async () => {
    await shown()
    win.dispatchEvent(new Event("cyfr:bring-back"))
    assert.deepEqual(pushed, [{target: hook.el, event: "bring_back", payload: {}}])

    const gone = hook
    hook.destroyed()
    hook = null
    win.dispatchEvent(new Event("cyfr:bring-back"))
    assert.deepEqual(pushed, [{target: gone.el, event: "bring_back", payload: {}}], "a layer gone hears nothing")
  })
})

describe("what a layer put away, kept for the tab", () => {
  const key = awayKey("system-layer")

  // A layer on a page that is not fullscreen; its pushes answer when the
  // test says (`answer`).
  function mountLayer(dataset, own = {}) {
    let answer = () => {}
    const el = {id: "system-layer", dataset, querySelector: () => dialog}
    hook = Object.assign(Object.create(SystemLayer), {
      el,
      framesSee: seenAtOnce,
      pushEventTo(target, event, payload) {
        pushed.push({target, event, payload})
        return new Promise((resolve) => (answer = resolve))
      },
      ...own
    })
    doc.fullscreenElement = null
    doc.pointerLockElement = null
    hook.mounted()
    return {el, answer: () => answer()}
  }

  const shows = () => calls.filter((call) => call.showModal).length

  test("the records its root lists are kept; a layer that starts is handed them and shows nothing " +
       "until it has answered; a ref no longer waiting leaves the set", async () => {
    // The page before: two cards put away, a third shown.
    mountLayer({open: "true", promptId: "p3", away: "r1 r2"})
    await flush()
    assert.equal(storage.getItem(key), JSON.stringify(["r1", "r2"]))
    hook.destroyed()
    hook = null
    calls.length = 0
    pushed.length = 0
    dialog.open = false

    // The reload: its layer drew r1's card again; r2's record has ended.
    const {el, answer} = mountLayer({open: "true", promptId: "confirmation-r1", away: ""})
    assert.deepEqual(pushed, [{target: el, event: "hold_away", payload: {refs: ["r1", "r2"]}}])
    await flush()
    assert.equal(shows(), 0, "nothing is shown before the layer answers")
    assert.equal(storage.getItem(key), JSON.stringify(["r1", "r2"]), "nor is the set rewritten")

    // The layer put r1's card away again and holds nothing of r2.
    Object.assign(el.dataset, {open: "false", promptId: "", away: "r1"})
    answer()
    await flush()
    assert.equal(shows(), 0)
    assert.equal(storage.getItem(key), JSON.stringify(["r1"]))
  })

  test("a reconnect closes what shows and hands the set to the new process, which shows nothing it " +
       "drew until then; the card it shows after opens afresh, its buttons held", async () => {
    let now = 1000
    mock.timers.enable({apis: ["setTimeout"]})
    try {
      // Y shown, its hold over; r1's card put away.
      const {el} = mountLayer({open: "true", promptId: "p-y", away: "r1"}, {clock: () => now})
      await flush()
      now += HOLD_MS
      mock.timers.tick(HOLD_MS)
      assert.equal(dialog.open, true)
      assert.equal(hook.layer.heldAt, null)
      assert.equal(storage.getItem(key), JSON.stringify(["r1"]))

      // The connection drops: what shows closes. The new process draws
      // r1's card, older than Y, and holds nothing away.
      hook.disconnected()
      assert.equal(dialog.open, false)
      Object.assign(el.dataset, {open: "true", promptId: "confirmation-r1", away: ""})
      hook.updated()
      await flush()
      assert.equal(dialog.open, false, "nothing shows during the hand-over")
      assert.equal(storage.getItem(key), JSON.stringify(["r1"]), "nor is the set rewritten")

      // The hand-over's answer, its patch applied before it resolves: r1's
      // card put away again and Y drawn, which opens afresh and holds.
      hook.pushEventTo = (target, event, payload) => {
        pushed.push({target, event, payload})
        Object.assign(el.dataset, {open: "true", promptId: "p-y", away: "r1"})
        return Promise.resolve()
      }
      hook.reconnected()
      assert.deepEqual(pushed.at(-1), {target: el, event: "hold_away", payload: {refs: ["r1"]}})
      await flush()
      assert.equal(dialog.open, true)
      assert.equal(hook.layer.heldAt, now)
      const confirm = controls.find((c) => c.name === "confirm")
      assert.equal(confirm.getAttribute("aria-disabled"), "true")
      const heard = {prevented: false}
      hook.onPress({
        type: "click",
        target: {closest: () => confirm},
        preventDefault: () => (heard.prevented = true),
        stopPropagation() {}
      })
      assert.equal(heard.prevented, true, "a press aimed at the card put away is not taken by Y")
      assert.equal(storage.getItem(key), JSON.stringify(["r1"]))
    } finally {
      mock.timers.reset()
    }
  })

  test("storage that refuses or holds no list keeps nothing and hands nothing: the layer shows what it draws",
       async () => {
    Object.defineProperty(globalThis, "sessionStorage", {
      configurable: true,
      get() {
        throw new Error("SecurityError")
      }
    })
    mountLayer({open: "true", promptId: "p1", away: "r1"})
    await flush()
    assert.deepEqual(pushed, [])
    assert.equal(shows(), 1)
    hook.destroyed()
    hook = null
    calls.length = 0
    dialog.open = false

    Object.defineProperty(globalThis, "sessionStorage", {value: storage, configurable: true, writable: true})
    storage.setItem(key, "{not a list")
    mountLayer({open: "true", promptId: "p1", away: ""})
    await flush()
    assert.deepEqual(pushed, [])
    assert.equal(shows(), 1)
    assert.equal(storage.getItem(key), null)
  })

  test("a reply that comes after the connection was lost hands nothing over: the set stays and " +
       "nothing shows", async () => {
    storage.setItem(key, JSON.stringify(["r1"]))
    const {answer} = mountLayer({open: "true", promptId: "question-r1", away: ""})
    hook.disconnected()
    answer()
    await flush()
    assert.deepEqual([storage.getItem(key), shows()], [JSON.stringify(["r1"]), 0])
  })

  test("a reply the layer refused hands nothing over: the set stays and nothing shows", async () => {
    storage.setItem(key, JSON.stringify(["r1"]))
    mountLayer({open: "true", promptId: "question-r1", away: ""}, {
      pushEventTo(target, event, payload) {
        pushed.push({target, event, payload})
        return Promise.resolve([{status: "rejected", reason: "timeout"}])
      }
    })
    await flush()
    assert.deepEqual([storage.getItem(key), shows()], [JSON.stringify(["r1"]), 0])
  })
})

describe("a prompt's buttons hold as it is drawn", () => {
  // The hook's clock and the hold's timer, moved together by the test.
  let now

  beforeEach(() => {
    now = 1000
    mock.timers.enable({apis: ["setTimeout"]})
    doc.fullscreenElement = null
    doc.pointerLockElement = null
  })

  afterEach(() => mock.timers.reset())

  const pass = (ms) => {
    now += ms
    mock.timers.tick(ms)
  }

  async function drawn(dataset = openPrompt()) {
    mount(dataset, {clock: () => now})
    await flush()
    assert.equal(dialog.open, true)
  }

  const buttons = () => controls.filter((c) => c.type === "button")
  const held = () => buttons().map((c) => [c.name, c.getAttribute("aria-disabled")])
  const asHeld = () => buttons().map((c) => [c.name, "true"])
  const asFree = () => buttons().map((c) => [c.name, null])

  // A press of `type` on the prompt, landing on `on` (a control, or the
  // prompt's text when null), as the dialog hears it first.
  function press(type, on = null) {
    const heard = {prevented: false, stopped: false}
    hook.onPress({
      type,
      target: {closest: (selector) => (selector === "button, a[href]" ? on : null)},
      preventDefault: () => (heard.prevented = true),
      stopPropagation: () => (heard.stopped = true)
    })
    return heard
  }

  test("the buttons draw as not yet pressable from the prompt's drawing until 500 ms have passed, and the fields never", async () => {
    await drawn()
    assert.equal(HOLD_MS, 500)
    assert.deepEqual(held(), asHeld())
    for (const field of controls.filter((c) => c.type !== "button")) {
      assert.equal(field.getAttribute("aria-disabled"), null, `${field.name} is no button`)
    }

    pass(499)
    assert.deepEqual(held(), asHeld())
    pass(1)
    assert.deepEqual(held(), asFree())
  })

  test("a click on a held button goes no further and starts the hold again; a click 500 ms after the last press is taken", async () => {
    await drawn()
    const confirm = controls.find((c) => c.name === "confirm")

    pass(80)
    assert.deepEqual(press("pointerdown", confirm), {prevented: false, stopped: false})
    assert.deepEqual(press("click", confirm), {prevented: true, stopped: true}, "a double click's second click, 80 ms after the drawing")

    pass(499)
    assert.deepEqual(held(), asHeld(), "the hold started again at the click")
    assert.deepEqual(press("keydown", confirm), {prevented: false, stopped: false})
    pass(499)
    assert.deepEqual(press("click", confirm), {prevented: true, stopped: true}, "499 ms after the key, still held")

    pass(500)
    assert.deepEqual(held(), asFree())
    assert.deepEqual(press("click", confirm), {prevented: false, stopped: false})
  })

  test("a click on the prompt's text while it holds is not dropped, and starts the hold again", async () => {
    await drawn()
    pass(300)
    assert.deepEqual(press("click"), {prevented: false, stopped: false})
    pass(300)
    assert.deepEqual(held(), asHeld())
    pass(200)
    assert.deepEqual(held(), asFree())
  })

  test("the next prompt in the queue holds its buttons from the moment it takes the last one's place", async () => {
    await drawn()
    pass(500)
    assert.deepEqual(held(), asFree())

    hook.el.dataset = openPrompt("p2")
    hook.updated()
    assert.deepEqual(held(), asHeld())
    pass(100)
    assert.deepEqual(press("click", controls.find((c) => c.name === "confirm")), {prevented: true, stopped: true})
  })

  test("a card whose footer offers another act holds its buttons from that moment, and the same acts drawn again do not", async () => {
    const offering = (acts) => ({...openPrompt("p1"), acts})
    await drawn(offering("Cancel||"))
    pass(500)
    assert.deepEqual(held(), asFree())

    hook.el.dataset = offering("Cancel|passkey|")
    hook.updated()
    assert.deepEqual(held(), asHeld())
    pass(100)
    assert.deepEqual(press("click", controls.find((c) => c.name === "confirm")), {prevented: true, stopped: true})

    pass(500)
    hook.updated()
    assert.deepEqual(held(), asFree())
  })

  test("a patch that drops the marks while the prompt holds is marked again, and one after the hold is not", async () => {
    await drawn()
    for (const button of buttons()) button.removeAttribute("aria-disabled")
    hook.updated()
    assert.deepEqual(held(), asHeld())

    pass(500)
    hook.updated()
    assert.deepEqual(held(), asFree())
  })
})

describe("two layers on one page", () => {
  // Every hook on a page hears every pushed event, as LiveView delivers
  // them (`window` events): the page's layer and the person's own panel's
  // each act only on the events that name them.
  let listeners, layers

  beforeEach(() => {
    listeners = []
    layers = []
  })

  afterEach(() => {
    for (const layer of layers) layer.destroyed()
  })

  const push = (event, payload) => {
    for (const listener of listeners) if (listener.event === event) listener.callback(payload)
  }

  // A layer element of its own id, its prompt shown in the top layer.
  function layer(id) {
    const own = fakeDialog(doc, calls, controls)
    const layerHook = Object.assign(Object.create(SystemLayer), {
      el: {id, dataset: openPrompt(`${id}-prompt`), querySelector: () => own},
      framesSee: seenAtOnce,
      handleEvent(event, callback) {
        listeners.push({event, callback})
      },
      pushEventTo(target, event, payload) {
        pushed.push({target: target.id, event, payload})
      }
    })
    layerHook.mounted()
    layers.push(layerHook)
    return {hook: layerHook, dialog: own}
  }

  test("each is its own element in the top layer, shown after the same exits", async () => {
    // Both layers ask the document to leave fullscreen; the one exit
    // settles them both.
    const exits = []
    doc.exitFullscreen = () => {
      calls.push("exitFullscreen")
      return new Promise((resolve) => exits.push(resolve))
    }
    const page = layer("system-layer")
    const panel = layer("system-layer-panel")
    assert.equal(page.dialog.open || panel.dialog.open, false, "shown before fullscreen was left")

    doc.fullscreenElement = null
    for (const settle of exits) settle()
    await flush()

    assert.equal(page.dialog.open, true)
    assert.equal(panel.dialog.open, true)
    assert.deepEqual(calls.filter((call) => call.showModal).map((call) => call.showModal), [
      {fullscreen: null, pointerLock: null},
      {fullscreen: null, pointerLock: null}
    ])
  })

  test("a form is submitted again by the layer the event names, once", () => {
    const submitted = []
    doc.getElementById = (id) => ({requestSubmit: () => submitted.push(id)})
    layer("system-layer")
    layer("system-layer-panel")

    push("system_layer:resubmit", {layer: "system-layer", form: "system-layer-credential"})
    push("system_layer:resubmit", {layer: "elsewhere", form: "vault-create-form"})
    push("system_layer:resubmit", {form: "unnamed-form"})

    assert.deepEqual(submitted, ["system-layer-credential"])
  })

  // Whether the tab opens, from the person's click, is the browser's: the
  // approval, share and join proofs show it with the popup blocker on.
  test("a confirmation's hop asks the window to open the account pages in a new tab, without an opener, for the layer the event names", () => {
    const opened = []
    const open = globalThis.open
    const tab = {opener: "this page"}
    globalThis.open = (url, target, features) => {
      opened.push([url, target, features])
      return tab
    }
    try {
      layer("system-layer")
      layer("system-layer-panel")
      const url = "https://cyfr.run/account/sign#eyJh"

      push("system_layer:hop", {layer: "system-layer-panel", url, ref: "cnr_a"})
      push("system_layer:hop", {layer: "elsewhere", url, ref: "cnr_a"})

      assert.deepEqual(opened, [[url, "_blank", undefined]])
      assert.equal(tab.opener, null)
      assert.deepEqual(pushed.filter(({event}) => event === "not_opened"), [])
    } finally {
      globalThis.open = open
    }
  })

  // A tab opened after the press, for a one-step proof, may be refused:
  // the layer is told, and draws the card with its one button.
  test("a hop the browser refused tells its layer, naming the record", () => {
    const open = globalThis.open
    globalThis.open = () => null
    try {
      layer("system-layer")
      push("system_layer:hop", {layer: "system-layer", url: "https://cyfr.run/account/sign#eyJh", ref: "cnr_a"})
      assert.deepEqual(pushed.filter(({event}) => event === "not_opened"), [
        {target: "system-layer", event: "not_opened", payload: {ref: "cnr_a"}}
      ])
    } finally {
      globalThis.open = open
    }
  })

  // On the CYFR app or a box's screen the device's own window confirms:
  // only its shell's confirmation page is opened, and only by its layer.
  test("a confirmation given on this device opens its shell's page alone", () => {
    const opened = []
    const open = globalThis.open
    const window = {opener: "this page"}
    globalThis.open = (url, target, features) => {
      opened.push([url, target, features])
      return window
    }
    try {
      layer("system-layer")
      const one = "http://127.0.0.1:7340/confirm?ref=cnr_a&one=1"
      push("system_layer:confirm_here", {layer: "system-layer", url: one, ref: "cnr_a"})
      push("system_layer:confirm_here", {layer: "elsewhere", url: one, ref: "cnr_a"})
      assert.deepEqual(opened, [[one, "_blank", undefined]])
      assert.equal(window.opener, null)
      assert.deepEqual(pushed.filter(({event}) => event === "not_opened"), [])
    } finally {
      globalThis.open = open
    }
  })

  // A window the device refused, or an address that is no shell page of
  // this device's, opens nothing: the layer is told, and draws the card.
  test("a device's window that does not open tells its layer, naming the record", () => {
    const open = globalThis.open
    globalThis.open = () => null
    try {
      layer("system-layer")
      push("system_layer:confirm_here", {layer: "system-layer", url: "http://127.0.0.1:7340/confirm?ref=cnr_a", ref: "cnr_a"})
      push("system_layer:confirm_here", {layer: "system-layer", url: "http://127.0.0.1:7340/lock", ref: "cnr_b"})
      assert.deepEqual(pushed.filter(({event}) => event === "not_opened").map(({payload}) => payload.ref), ["cnr_a", "cnr_b"])
    } finally {
      globalThis.open = open
    }
  })

  test("a form is marked and emptied by its own layer alone", () => {
    const resets = []
    doc.getElementById = (id) => ({querySelectorAll: () => (resets.push(id), [])})
    const page = layer("system-layer")
    const panel = layer("system-layer-panel")

    push("system_layer:mark", {layer: "system-layer", form: "vault-create-form", prompt: "confirmation-cnr_a"})
    assert.equal(page.hook.marks.size, 1)
    assert.equal(panel.hook.marks.size, 0)

    push("system_layer:clear", {layer: "system-layer-panel", prompt: "confirmation-cnr_a", form: "other-form"})
    assert.equal(page.hook.marks.size, 1, "another layer's end clears nothing of this one's")

    push("system_layer:clear", {layer: "system-layer", prompt: "confirmation-cnr_a", form: "vault-create-form"})
    assert.equal(page.hook.marks.size, 0)
    assert.deepEqual(resets, ["other-form", "vault-create-form"])
  })
})

describe("the page's frames while a modal prompt is open", () => {
  // A frame element: its attributes, and `inert` as its bridge sets it
  // (`hooks/iframe_bridge.js`: `this.el.inert = ...`), each write by anyone
  // recorded where a MutationObserver would see it.
  function fakeFrame(name, attrs = {}) {
    const attributes = new Map(Object.entries(attrs))
    const frame = {
      nodeName: "IFRAME",
      name,
      attributes,
      hasAttribute: (attr) => attributes.has(attr),
      getAttribute: (attr) => (attributes.has(attr) ? attributes.get(attr) : null),
      setAttribute(attr, value) {
        attributes.set(attr, String(value))
        written(frame, attr)
      },
      removeAttribute(attr) {
        attributes.delete(attr)
        written(frame, attr)
      },
      set inert(value) {
        if (value) frame.setAttribute("inert", "")
        else frame.removeAttribute("inert")
      },
      get inert() {
        return attributes.has("inert")
      }
    }
    return frame
  }

  // A MutationObserver over the fake page: it hears every attribute write
  // and every added node, and is told of them when the test says so.
  let queue = []
  let observers = []
  function written(target, attributeName) {
    for (const observer of observers) {
      if (observer.watching && observer.options.attributes && observer.options.attributeFilter.includes(attributeName)) {
        queue.push({observer, record: {type: "attributes", target, attributeName}})
      }
    }
  }
  class FakeObserver {
    constructor(callback) {
      this.callback = callback
      this.watching = false
      observers.push(this)
    }
    observe(target, options) {
      this.target = target
      this.options = options
      this.watching = true
    }
    disconnect() {
      this.watching = false
      queue = queue.filter((entry) => entry.observer !== this)
    }
    takeRecords() {
      const mine = queue.filter((entry) => entry.observer === this).map((entry) => entry.record)
      queue = queue.filter((entry) => entry.observer !== this)
      return mine
    }
  }
  // What a browser does at the end of the task: each observer is handed
  // the records queued for it.
  const deliver = () => {
    for (const observer of observers) {
      const records = observer.takeRecords()
      if (records.length && observer.watching) observer.callback(records)
    }
  }
  const added = (observer, nodes) => observer.callback([{type: "childList", addedNodes: nodes}])

  let frames, styles, layers

  beforeEach(() => {
    queue = []
    observers = []
    globalThis.MutationObserver = FakeObserver
    frames = [fakeFrame("live"), fakeFrame("frozen", {inert: "", style: "color: red"})]
    styles = []
    doc.querySelectorAll = (selector) => (selector === "iframe" ? frames : [])
    doc.body = {}
    doc.head = {
      appendChild(node) {
        styles.push(node)
        node.remove = () => styles.splice(styles.indexOf(node), 1)
      }
    }
    doc.createElement = (tag) => ({tag, attributes: {}, setAttribute(name, value) { this.attributes[name] = value }})
    layers = []
  })

  afterEach(() => {
    for (const layer of layers) layer.destroyed()
    delete globalThis.MutationObserver
    delete doc.body
    delete doc.head
    delete doc.createElement
  })

  // A layer's hook on its own element and dialog, and the frames' moment to
  // see a fullscreen exit `see`.
  function layer(id, dataset, see = seenAtOnce) {
    const own = fakeDialog(doc, calls, controls)
    const layerHook = Object.assign(Object.create(SystemLayer), {
      el: {id, dataset, querySelector: () => own},
      framesSee: see,
      pushEventTo() {}
    })
    layerHook.mounted()
    layers.push(layerHook)
    return {hook: layerHook, dialog: own}
  }

  const closeLayer = (hook) => {
    hook.el.dataset = {open: "false", promptId: ""}
    hook.updated()
  }

  // The layer's stylesheet hides every frame; each frame is inert.
  const covered = () => styles.length === 1 && /iframe\s*\{\s*visibility:\s*hidden !important;\s*\}/.test(styles[0].textContent)
  const hidden = (frame) => covered() && frame.hasAttribute("inert")
  const untouched = (frame, attrs) => JSON.stringify([...frame.attributes]) === JSON.stringify(Object.entries(attrs))

  test("on a page that is not fullscreen, every frame is hidden and inert before anything else, and so before the prompt shows", async () => {
    doc.fullscreenElement = null
    doc.pointerLockElement = null
    const {dialog: shown} = layer("system-layer", openPrompt())

    assert.ok(frames.every(hidden))
    assert.equal(calls.length, 0, "hidden before the dialog is shown")
    assert.equal(frames[1].getAttribute("style"), "color: red", "no attribute the server renders is written")

    await flush()
    assert.equal(shown.open, true)
    assert.ok(frames.every(hidden), "still hidden while the prompt shows")
  })

  test("on a fullscreen page, the frames are hidden once the exit settled and they saw it, and only then is the prompt shown", async () => {
    let seen
    const see = () => new Promise((resolve) => (seen = resolve))
    const {dialog: shown} = layer("system-layer", openPrompt(), see)

    assert.deepEqual(calls, ["exitPointerLock", "exitFullscreen"])
    assert.ok(!covered(), "a frame hidden before it saw the exit would keep its fullscreen")

    doc.settle()
    await flush()
    assert.ok(!covered())
    assert.equal(shown.open, false, "not shown while the frames are still to see the exit")

    seen()
    await flush()
    assert.ok(frames.every(hidden))
    assert.equal(shown.open, true)
  })

  // The page's layer and the desktop's each draw the one record a change of
  // the desktop's waits on: the last shown is the one a person sees.
  test("of two layers' prompts the last shown is drawn, and the one beneath again once it closes", async () => {
    doc.fullscreenElement = null
    const beneath = layer("system-layer-desktop", openPrompt("devices"))
    beneath.dialog.id = "system-layer-desktop-dialog"
    await flush()
    const hides = (id) => styles[0].textContent.includes(`#${id} { visibility: hidden; }`)
    assert.ok(!hides("system-layer-desktop-dialog"), "alone, it is drawn")

    const over = layer("system-layer", openPrompt("record"))
    over.dialog.id = "system-layer-dialog"
    await flush()
    assert.ok(hides("system-layer-desktop-dialog"), "the panel beneath shows around the one over it")
    assert.ok(!hides("system-layer-dialog"))
    assert.ok(covered())

    closeLayer(over.hook)
    assert.ok(!hides("system-layer-desktop-dialog"), "left hidden once it was alone again")
    assert.ok(covered())
  })

  test("when the prompt closes, each frame is left as its server and bridge last made it", async () => {
    doc.fullscreenElement = null
    const {hook} = layer("system-layer", openPrompt())
    await flush()

    closeLayer(hook)
    const [live, frozen] = frames
    assert.equal(styles.length, 0, "the stylesheet is gone")
    assert.ok(untouched(live, {}))
    assert.ok(untouched(frozen, {inert: "", style: "color: red"}), "a frozen frame stays inert")
  })

  test("a frame its bridge thawed while a prompt was open is live once it closes, as the review's probe showed", () => {
    doc.fullscreenElement = null
    const canvas = fakeFrame("canvas", {inert: ""})
    frames = [canvas]
    const {hook} = layer("system-layer", openPrompt())
    assert.ok(hidden(canvas))

    // The app over it closed itself: the bridge thawed the canvas.
    canvas.inert = false
    deliver()
    assert.ok(hidden(canvas), "inert again while the prompt shows")

    closeLayer(hook)
    assert.equal(canvas.inert, false, "the live canvas was left inert by the restore")
  })

  test("the review's probe: with no observer at all, a frame thawed during the prompt is never made inert again", async () => {
    const {cover} = await import("../../js/system_layer/index.js")
    delete globalThis.MutationObserver
    // Frozen behind a full app when the prompt opened; and a live frame,
    // which shows the page was covered.
    const canvas = fakeFrame("canvas", {inert: ""})
    const live = fakeFrame("live")
    const page = {querySelectorAll: () => [canvas, live]}
    const probeLayer = {}

    cover(probeLayer, true, page)
    assert.equal(live.inert, true, "the page was covered")
    canvas.inert = false // the app closed itself; the canvas thawed: IframeBridge._apply("live")
    cover(probeLayer, false, page)
    assert.equal(canvas.inert, false, "the live canvas was left inert by the restore")
    assert.equal(live.inert, false)
  })

  test("focus goes back to the frame that had it only once the frame is shown and live again", () => {
    doc.fullscreenElement = null
    const [live] = frames
    let seenAtFocus = null
    live.focus = () => {
      seenAtFocus = {hidden: hidden(live), inert: live.inert}
      doc.activeElement = live
    }
    doc.activeElement = live

    const {hook} = layer("system-layer", openPrompt())
    assert.ok(hidden(live))

    closeLayer(hook)
    assert.deepEqual(seenAtFocus, {hidden: false, inert: false})
    assert.equal(doc.activeElement, live)
  })

  test("a shown prompt closes its dialog with the frames still hidden, then gives them back, then focus", async () => {
    doc.fullscreenElement = null
    const [live] = frames
    const order = []
    live.focus = () => {
      order.push({focus: {hidden: hidden(live), inert: live.inert}})
      doc.activeElement = live
    }
    doc.activeElement = live

    const {hook, dialog} = layer("system-layer", openPrompt())
    await flush()
    assert.equal(dialog.open, true, "the prompt is shown")

    const close = dialog.close.bind(dialog)
    dialog.close = () => {
      order.push({close: {hidden: hidden(live)}})
      close()
    }

    closeLayer(hook)
    assert.deepEqual(order, [{close: {hidden: true}}, {focus: {hidden: false, inert: false}}])
  })

  test("a frame frozen while a prompt was open stays inert once it closes", () => {
    doc.fullscreenElement = null
    const {hook} = layer("system-layer", openPrompt())
    const [live] = frames

    // The shell froze it: the bridge made it inert, over the layer's own.
    live.inert = true
    deliver()

    closeLayer(hook)
    assert.equal(live.inert, true)
  })

  test("a render that drops the layer's inert from a live frame finds it inert again until the prompt closes", () => {
    doc.fullscreenElement = null
    const {hook} = layer("system-layer", openPrompt())
    const [live] = frames

    live.removeAttribute("inert")
    deliver()
    assert.ok(hidden(live))

    closeLayer(hook)
    assert.ok(untouched(live, {}))
  })

  test("with two layers on the page, a frame stays hidden while either has a modal prompt open", async () => {
    const page = layer("system-layer", openPrompt("page"))
    const panel = layer("system-layer-panel", openPrompt("panel"))
    doc.settle()
    await flush()
    assert.ok(frames.every(hidden))

    closeLayer(page.hook)
    assert.ok(frames.every(hidden), "the panel's prompt is still open")

    closeLayer(panel.hook)
    assert.equal(styles.length, 0)
    assert.ok(untouched(frames[0], {}))
  })

  test("a frame added while a prompt is open is made inert as it arrives, and given back", () => {
    doc.fullscreenElement = null
    const {hook} = layer("system-layer", openPrompt())
    const [observer] = observers
    assert.deepEqual(observer.options, {childList: true, subtree: true, attributes: true, attributeFilter: ["inert"]})

    const arrived = fakeFrame("arrived")
    const wrapper = {nodeName: "DIV", querySelectorAll: (selector) => (selector === "iframe" ? [arrived] : [])}
    added(observer, [wrapper])
    assert.ok(hidden(arrived))

    closeLayer(hook)
    assert.equal(observer.watching, false)
    assert.equal(arrived.hasAttribute("inert"), false)
  })

  test("a layer that goes while its prompt is open gives the frames back", () => {
    doc.fullscreenElement = null
    const {hook} = layer("system-layer", openPrompt())
    assert.ok(frames.every(hidden))

    hook.destroyed()
    layers.splice(layers.indexOf(hook), 1)
    assert.equal(styles.length, 0)
    assert.ok(untouched(frames[0], {}))
    assert.ok(untouched(frames[1], {inert: "", style: "color: red"}))
  })

  test("a layer destroyed while its frames are still to see the exit never hides them, as the review's probe showed", async () => {
    let seen
    const {hook} = layer("system-layer", openPrompt(), () => new Promise((resolve) => (seen = resolve)))
    doc.settle()
    await flush()
    assert.equal(typeof seen, "function", "the frames' moment is running")
    assert.ok(!covered(), "not yet hidden")

    // The layer goes (its view unmounted, a navigation) before the moment ends.
    hook.destroyed()
    layers.splice(layers.indexOf(hook), 1)
    seen()
    await flush()
    assert.ok(!covered(), "a destroyed layer hid the frames")
    assert.equal(hook.layer.phase, "hidden", "its state machine ended")

    // Another layer opens and closes a prompt later on a page that is not fullscreen.
    doc.fullscreenElement = null
    const other = layer("system-layer-panel", openPrompt("later"))
    await flush()
    assert.ok(frames.every(hidden))
    closeLayer(other.hook)
    await flush()

    assert.ok(!covered())
    assert.ok(untouched(frames[0], {}))
    assert.ok(untouched(frames[1], {inert: "", style: "color: red"}))
  })
})

// ---------------------------------------------------------------------------
// The newcomer pages' screen 2: the recovery code the page pushes once, and
// Copy
// ---------------------------------------------------------------------------

describe("the account pages' hop and return", () => {
  let location, history

  beforeEach(() => {
    location = Object.getOwnPropertyDescriptor(globalThis, "location")
    history = Object.getOwnPropertyDescriptor(globalThis, "history")
  })

  afterEach(() => {
    if (location) Object.defineProperty(globalThis, "location", location)
    else delete globalThis.location
    if (history) Object.defineProperty(globalThis, "history", history)
    else delete globalThis.history
  })

  // The address, with its fragment, and the history entry it rewrites.
  function address(hash) {
    const replaced = []
    const assigned = []
    Object.defineProperty(globalThis, "location", {
      configurable: true,
      value: {hash, pathname: "/login", search: "", assign: (url) => assigned.push(url)}
    })
    Object.defineProperty(globalThis, "history", {
      configurable: true,
      value: {state: null, replaceState: (_state, _title, url) => replaced.push(url)}
    })
    return {replaced, assigned}
  }

  // An element of the hop and return, in `mode`, with the events it hands
  // its page and the events its page pushes to it.
  function account(mode) {
    const events = []
    const listeners = {}
    const el = {dataset: {account: mode}}
    const page = Object.assign(Object.create(SystemLayer), {
      el,
      pushEvent: (event, payload) => events.push({event, payload}),
      handleEvent: (event, callback) => (listeners[event] = callback)
    })
    page.mounted()
    return {page, events, listeners}
  }

  test("the return hands its page the answer once, and takes it from the address", () => {
    const {replaced} = address("#eyJhbnN3ZXIiOjF9")
    const {page, events} = account("return")

    assert.deepEqual(events, [{event: "account_answer", payload: {answer: "eyJhbnN3ZXIiOjF9"}}])
    assert.deepEqual(replaced, ["/login"])

    // A reconnect hands nothing again.
    page.reconnected()
    assert.equal(events.length, 1)
  })

  test("a return with no fragment hands nothing", () => {
    address("")
    const {events} = account("return")
    assert.deepEqual(events, [])
  })

  for (const mode of ["setup", "invite"]) {
    test(`the ${mode} page hands its page the fragment's token, again on a reconnect`, () => {
      address("#ab12")
      const {page, events} = account(mode)
      page.reconnected()
      assert.deepEqual(events, [
        {event: "account_token", payload: {token: "ab12"}},
        {event: "account_token", payload: {token: "ab12"}}
      ])
    })
  }

  for (const mode of ["setup", "invite"]) {
    test(`the ${mode} page hands its page the new token when another link is pasted into its tab, and stops when it goes`, () => {
      const was = {add: globalThis.addEventListener, remove: globalThis.removeEventListener}
      const target = new EventTarget()
      globalThis.addEventListener = target.addEventListener.bind(target)
      globalThis.removeEventListener = target.removeEventListener.bind(target)
      try {
        address("#ab12")
        const {page, events} = account(mode)
        globalThis.location.hash = "#cd34"
        target.dispatchEvent(new Event("hashchange"))
        page.destroyed()
        globalThis.location.hash = "#ef56"
        target.dispatchEvent(new Event("hashchange"))
        assert.deepEqual(events, [
          {event: "account_token", payload: {token: "ab12"}},
          {event: "account_token", payload: {token: "cd34"}}
        ])
      } finally {
        globalThis.addEventListener = was.add
        globalThis.removeEventListener = was.remove
      }
    })
  }

  test("the hop sends the browser to the account pages alone", () => {
    const {assigned} = address("")
    const {listeners} = account("return")

    listeners["account:hop"]({url: "https://cyfr.run/account/sign#eyJh"})
    listeners["account:hop"]({url: "http://localhost:4000/account/new#name=mira&request=eyJh"})
    listeners["account:hop"]({url: "javascript:alert(1)"})
    listeners["account:hop"]({url: "https://cyfr.run/elsewhere#eyJh"})
    listeners["account:hop"]({url: null})

    assert.deepEqual(assigned, [
      "https://cyfr.run/account/sign#eyJh",
      "http://localhost:4000/account/new#name=mira&request=eyJh"
    ])
  })

  // Whether the tab then closes is the browser's: the approval, share and
  // join proofs show it.
  test("the return asks its window to close on account:close", () => {
    address("")
    const {listeners} = account("return")
    const original = globalThis.close
    let closed = 0
    globalThis.close = () => closed++
    try {
      listeners["account:close"]({})
    } finally {
      globalThis.close = original
    }
    assert.equal(closed, 1)
  })

  test("hop, openTab and takeFragment ask nothing of what is not there", () => {
    assert.doesNotThrow(() => hop(null, "https://cyfr.run/account/sign#x"))
    assert.doesNotThrow(() => openTab({}, "https://cyfr.run/account/sign#x"))
    assert.equal(takeFragment(null, null, null), "")
    assert.equal(takeFragment({hash: "#x", pathname: "/login", search: ""}, null, null), "x")
  })
})

describe("a confirmed change's repeat in the browser", () => {
  test("the form that typed it is submitted again, as typed", () => {
    const submitted = []
    const doc = {getElementById: (id) => (id === "system-layer-credential" ? {requestSubmit: () => submitted.push(id)} : null)}

    resubmit(doc, "system-layer-credential")
    resubmit(doc, "gone")
    assert.deepEqual(submitted, ["system-layer-credential"])
  })

  test("every form in a prompt is emptied as it closes", () => {
    const reset = []
    const dialog = {querySelectorAll: (selector) => (selector === "form" ? [{reset: () => reset.push(1)}, {reset: () => reset.push(2)}] : [])}

    clearForms(dialog)
    assert.deepEqual(reset, [1, 2])
  })
})

describe("a page's typed form, marked with its prompt", () => {
  function fakeForms() {
    const make = (id) => {
      const fields = [
        {name: "name", value: "My key", defaultValue: ""},
        {name: "destination_hosts", value: "api.example.com", defaultValue: ""},
        {name: "typed_secret[value]", value: "sk-typed", defaultValue: ""}
      ]
      return {
        id,
        fields,
        querySelectorAll: (selector) => {
          const [, start] = selector.match(/^\[name\^="(.+)"\]$/)
          return fields.filter(({name}) => name.startsWith(start))
        },
        get emptied() {
          return fields[2].value === ""
        }
      }
    }
    const forms = [make("vault-client-form"), make("vault-create-form"), make("vault-rotate-form")]
    const doc = {getElementById: (id) => forms.find((form) => form.id === id) || null}
    return {doc, forms}
  }

  test("is emptied of its secret when that prompt ends, keeps what else was typed, and no other form is touched", () => {
    const {doc, forms} = fakeForms()
    const marks = new Map()
    markForm(marks, "vault-client-form", "confirmation-cnr_a")
    markForm(marks, "vault-create-form", "confirmation-cnr_b")
    markForm(marks, "gone", "confirmation-cnr_c")

    clearMarked(doc, marks, "confirmation-cnr_a", "vault-client-form")
    assert.deepEqual(forms[0].fields.map(({value}) => value), ["My key", "api.example.com", ""])
    assert.equal(forms[1].emptied, false)
    assert.equal(marks.has("confirmation-cnr_a"), false)
    assert.equal(marks.has("confirmation-cnr_b"), true)

    // A form that is gone from the page is skipped.
    clearMarked(doc, marks, "confirmation-cnr_c", "gone")
    assert.equal(forms[1].emptied, false)
  })

  test("the mark is held apart from the form, so a re-render that drops the form's attributes keeps it", () => {
    const {doc, forms} = fakeForms()
    const marks = new Map()
    markForm(marks, "vault-create-form", "confirmation-cnr_b")

    // The form carries no mark of its own a LiveView patch could remove;
    // the prompt's end clears it by the id the mark holds.
    assert.equal(Object.keys(forms[1]).includes("attributes"), false)
    clearMarked(doc, marks, "confirmation-cnr_b")
    assert.equal(forms[1].emptied, true)
  })

  test("the form a prompt's end names is emptied of its secret even with no mark here", () => {
    const {doc, forms} = fakeForms()
    clearMarked(doc, new Map(), "confirmation-cnr_z", "vault-rotate-form")
    assert.equal(forms[2].emptied, true)
  })

  test("a reconnect empties every marked form of its secret: its prompts ended with the old page process", () => {
    const {doc, forms} = fakeForms()
    const marks = new Map()
    markForm(marks, "vault-client-form", "confirmation-cnr_a")
    markForm(marks, "vault-rotate-form", "confirmation-cnr_b")

    clearAllMarked(doc, marks)
    assert.deepEqual(forms.map((form) => form.emptied), [true, false, true])
    assert.equal(marks.size, 0)

    let handed = 0
    SystemLayer.reconnected.call({marks: undefined, handAway: () => handed++})
    assert.equal(handed, 1, "and the new layer is handed what this tab put away")
  })
})

describe("a question's countdown", () => {
  test("ticks only while a countdown is drawn, one ticker at a time, and moves its text each second", () => {
    const deadline = "2026-11-19T10:00:00Z"
    const timers = new Map()
    let next = 1
    let clock = Date.parse(deadline) - 125000
    const real = {setInterval: globalThis.setInterval, clearInterval: globalThis.clearInterval, now: Date.now}
    globalThis.setInterval = (callback, ms) => (timers.set(next, {callback, ms}), next++)
    globalThis.clearInterval = (id) => timers.delete(id)
    Date.now = () => clock
    const countdownOn = () => ({attrs: {datetime: deadline, "data-countdown": ""}, textContent: "", getAttribute(name) { return this.attrs[name] }})

    try {
      mount({open: "false", promptId: ""})
      assert.equal(timers.size, 0, "no ticker before a question is drawn")

      dialog.countdown = countdownOn()
      hook.updated()
      assert.equal(timers.size, 1, "a ticker while a countdown is drawn")
      assert.equal(dialog.countdown.textContent, "2:05 left")
      hook.updated()
      assert.equal(timers.size, 1, "never two at once")

      const [{callback, ms}] = timers.values()
      assert.equal(ms, 1000)
      clock += 1000
      callback()
      assert.equal(dialog.countdown.textContent, "2:04 left", "the ticker moves the text")

      dialog.countdown = null
      hook.updated()
      assert.equal(timers.size, 0, "no ticker after the card goes")

      dialog.countdown = countdownOn()
      hook.updated()
      assert.equal(timers.size, 1)
      hook.destroyed()
      hook = null
      assert.equal(timers.size, 0, "no ticker once the layer is destroyed")
    } finally {
      globalThis.setInterval = real.setInterval
      globalThis.clearInterval = real.clearInterval
      Date.now = real.now
    }
  })
})

describe("times", () => {
  // The browser's zone, as Node reads it from TZ, set for one test and put back.
  const inZone = (zone, run) => {
    const was = process.env.TZ
    process.env.TZ = zone
    try { return run() } finally { if (was === undefined) delete process.env.TZ; else process.env.TZ = was }
  }

  test("each time the layer marks local is shown in the browser's own zone, named, and any other text is left", () => {
    const at = "2026-11-14T09:00:00Z"
    const marked = {attrs: {datetime: at}, textContent: at, getAttribute(name) { return this.attrs[name] }}
    const unreadable = {attrs: {datetime: "soon"}, textContent: "soon", getAttribute(name) { return this.attrs[name] }}
    const asked = []
    inZone("Asia/Singapore", () => localTimes({querySelectorAll: (selector) => (asked.push(selector), [marked, unreadable])}, "en-GB"))
    assert.deepEqual(asked, ["time[data-local]"])
    assert.equal(marked.textContent, "14 Nov 2026, 17:00 GMT+8")
    assert.equal(unreadable.textContent, "soon")
  })

  test("a question's deadline shows its hour alone today, and its date beside it on another day", () => {
    const now = new Date(2026, 10, 19, 9, 0)
    const make = (at) => ({attrs: {datetime: at.toISOString(), "data-local": "clock"}, textContent: "", getAttribute(name) { return this.attrs[name] }})
    const today = make(new Date(2026, 10, 19, 16, 14))
    const tomorrow = make(new Date(2026, 10, 20, 0, 5))
    localTimes({querySelectorAll: () => [today, tomorrow]}, "en-US", now)
    // ICU's spacing before AM/PM differs between releases: the hour is read, not the space.
    assert.match(today.textContent, /^4:14\s?PM$/u)
    assert.match(tomorrow.textContent, /^Nov 20, 12:05\s?AM$/u)
  })

  test("a day shows its month and day alone this year, and its year beside them in another", () => {
    const now = new Date(2026, 11, 17, 9, 0)
    const make = (at) => ({attrs: {datetime: at.toISOString(), "data-local": "day"}, textContent: "", getAttribute(name) { return this.attrs[name] }})
    const coming = make(new Date(2026, 11, 24, 6, 46))
    const lastYear = make(new Date(2025, 11, 12, 23, 30))
    localTimes({querySelectorAll: () => [coming, lastYear]}, "en-US", now)
    assert.equal(coming.textContent, "Dec 24")
    assert.equal(lastYear.textContent, "Dec 12, 2025")
  })

  // Two terminals of one program are told apart by the second each opened.
  test("a time marked for its second shows it, in either form", () => {
    const at = "2026-11-14T09:00:07Z"
    const make = (attrs) => ({attrs: {datetime: at, ...attrs}, textContent: "", getAttribute(name) { return this.attrs[name] }})
    const full = make({"data-seconds": ""})
    const clock = make({"data-local": "clock", "data-seconds": ""})
    const now = new Date("2026-11-14T10:00:00Z")
    inZone("Asia/Singapore", () => localTimes({querySelectorAll: () => [full, clock]}, "en-GB", now))
    assert.match(full.textContent, /^14 Nov 2026, 17:00:07 GMT\+8$/u)
    assert.equal(clock.textContent, "17:00:07")
  })

  test("a question's countdown reads the time left until its deadline, and stays at zero past it", () => {
    const deadline = Date.UTC(2026, 10, 19, 10, 0, 0)
    for (const [secondsBefore, text] of [
      [581, "9:41 left"],
      [600, "10:00 left"],
      [59.5, "0:59 left"],
      [3723, "1:02:03 left"],
      [1, "0:01 left"],
      [0, "0:00 left"],
      [-5, "0:00 left"]
    ]) assert.equal(countdown(deadline, deadline - secondsBefore * 1000), text, String(secondsBefore))
  })

  test("each countdown the layer marks is written from its deadline on a fixed clock, and any other is left", () => {
    const at = "2026-11-19T10:00:00Z"
    const make = (datetime) => ({attrs: {datetime, "data-countdown": ""}, textContent: "", getAttribute(name) { return this.attrs[name] }})
    const marked = make(at)
    const unreadable = make("soon")
    const asked = []
    const root = {querySelectorAll: (selector) => (asked.push(selector), [marked, unreadable])}
    countdowns(root, Date.parse(at) - 125000)
    assert.deepEqual(asked, ["time[data-countdown]"])
    assert.equal(marked.textContent, "2:05 left")
    assert.equal(unreadable.textContent, "")
    countdowns(root, Date.parse(at) - 124000)
    assert.equal(marked.textContent, "2:04 left")
  })

  test("a page's own times are shown in the browser's own zone when it mounts and on every update", () => {
    const at = "2026-11-14T09:00:00Z"
    const time = {attrs: {datetime: at}, textContent: at, getAttribute(name) { return this.attrs[name] }}
    const page = Object.assign(Object.create(LocalTimes), {el: {querySelectorAll: () => [time]}})

    const shown = inZone("Asia/Singapore", () => shownTime(at))
    assert.match(shown, /GMT\+8$/u)

    inZone("Asia/Singapore", () => page.mounted())
    assert.equal(time.textContent, shown)

    time.textContent = at
    inZone("Asia/Singapore", () => page.updated())
    assert.equal(time.textContent, shown)
  })
})

describe("a menu's keys", () => {
  test("the arrows move to the next and the previous item, stopping at either end; Home and End to the first and the last; any other key moves nothing", async () => {
    const {menuStep} = await import("../../js/system_layer/index.js")
    assert.equal(menuStep(3, 0, "ArrowDown"), 1)
    assert.equal(menuStep(3, 2, "ArrowDown"), 2)
    assert.equal(menuStep(3, 1, "ArrowUp"), 0)
    assert.equal(menuStep(3, 0, "ArrowUp"), 0)
    assert.equal(menuStep(3, 1, "Home"), 0)
    assert.equal(menuStep(3, 0, "End"), 2)
    assert.equal(menuStep(3, 0, "Tab"), null)
    assert.equal(menuStep(0, -1, "ArrowDown"), null)
  })

  test("the menu takes the focus on its first item, walks by the arrows and Escape closes it, the focus back on its button", async () => {
    const {Menu} = await import("../../js/system_layer/index.js")
    const focused = []
    const item = (name) => ({name, focus: () => focused.push(name)})
    const items = [item("first"), item("second")]
    const opener = {focus: () => focused.push("opener")}
    const listeners = {}
    const el = {
      id: "person-actions-usr_1",
      querySelectorAll: () => items,
      addEventListener: (type, fun) => (listeners[type] = fun)
    }
    const pushed = []
    const saved = globalThis.document
    globalThis.document = {querySelector: (selector) => (selector === '[aria-controls="person-actions-usr_1"]' ? opener : null)}

    try {
      const hook = Object.assign(Object.create(Menu), {el, pushEvent: (event, payload) => pushed.push([event, payload])})
      hook.mounted()
      const key = (key, target) => listeners.keydown({key, target, preventDefault() {}})
      key("ArrowDown", items[0])
      key("ArrowDown", items[1])
      key("Escape", items[1])
      assert.deepEqual(focused, ["first", "second", "second", "opener"])
      assert.deepEqual(pushed, [["menu_shut", {}]])
    } finally {
      globalThis.document = saved
    }
  })
})
