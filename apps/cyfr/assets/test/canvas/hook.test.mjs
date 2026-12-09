// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, describe, test} from "node:test"

import Canvas from "../../js/canvas/index.js"
import {
  CREDENTIAL_CLOSED_EVENT,
  FRAME_STATE_EVENT,
  TO_CANVAS_EVENT,
  acting,
  bearerSignal,
  credentialSignal,
  frameSignal,
  installedSignal,
  nextStanding
} from "../../js/canvas/signals.js"
import IframeBridge, {FOCUS_WAIT_MS} from "../../js/hooks/iframe_bridge.js"
import {createClient} from "../../js/sdk/client.js"
import {CREDENTIAL, HANDSHAKE, decodeToFrame} from "../../js/sdk/wire.js"
// The fixture is tests/fixtures/tincture_wire.json: the bridge reads its
// canvas.handshake rows and posts its canvas.to_frame messages.
import {eventually, fixture, frameWindow} from "../sdk/support.mjs"

const FRAME = "frm_01a09fee2e4f"
const OTHER = "frm_02b10aaa3f5e"

// A window the hook reads its width from and listens to for resizes.
let listeners
beforeEach(() => {
  listeners = {}
  globalThis.window = {
    innerWidth: 1280,
    addEventListener: (type, fn) => (listeners[type] = fn),
    removeEventListener: (type) => delete listeners[type]
  }
})
afterEach(() => {
  delete globalThis.window
})

// A frame element: an event target carrying the bridge's data attributes.
function frameElement(id, state = "live", dataset = {}) {
  const el = new EventTarget()
  el.dataset = {frameId: id, frameState: state, ...dataset}
  el.contentWindow = {postMessage() {}}
  return el
}

// A canvas frame, with the box it is drawn in, inside its wrapper as the
// layer draws it: shown unless told otherwise, and inert only as set.
function canvasFrame(id, box = {x: 0, y: 0, width: 1024, height: 768}, state = "live") {
  const el = frameElement(id, state, {frameKind: "canvas"})
  el.getBoundingClientRect = () => box
  el.wrapper = {dataset: {canvasShown: "true"}, inert: false}
  el.closest = (selector) => {
    if (selector === "[data-canvas-shown]") return el.wrapper
    if (selector === "[inert]") return el.inert ? el : el.wrapper.inert ? el.wrapper : null
    return null
  }
  return el
}

// A frame's container as the canvas renders it: where it is placed, whether
// it is shown, and its box.
function container(place, shown, box) {
  return {dataset: {canvasPlace: place}, shown, getBoundingClientRect: () => box}
}

// The canvas layer as the server renders it: its geometry and status
// hosts, the frames inside it, the containers of the shown frames and the
// edge strip, and, as `hook`, the hook's own element inside it, which
// carries the column list and holds nothing. Anything read of the layer
// through the hook's element fails.
function canvasElement({frames = [], containers = [], id = "canvas"} = {}) {
  const style = {textContent: "", isConnected: true}
  const geometry = {appended: [], appendChild: (child) => geometry.appended.push(child)}
  const marker = {dataset: {canvasConnection: "connected"}, hidden: true}
  const events = new EventTarget()
  const ownerDocument = {createElement: () => style}
  const notTheLayer = () => {
    throw new Error("the hook's own element is not the layer")
  }

  const layer = {
    id,
    ownerDocument,
    getBoundingClientRect: () => ({width: 1024, height: 768}),
    querySelector(selector) {
      if (selector === `#${id}-geometry`) return geometry
      if (selector === `#${id}-frames`) return layer.framesHost
      if (selector === `#${id}-status [data-canvas-connection]`) return marker
      return null
    },
    querySelectorAll(selector) {
      if (selector === "iframe[data-frame-id]") return frames
      if (selector === '[data-canvas-shown="true"]') return containers.filter((c) => c.shown)
      return []
    },
    addEventListener: (type, fn) => events.addEventListener(type, fn),
    removeEventListener: (type, fn) => events.removeEventListener(type, fn),
    dispatch: (event) => events.dispatchEvent(event),
    style,
    geometry,
    marker
  }

  layer.hook = {
    id: `${id}-hook`,
    parentElement: layer,
    dataset: {posture: "desk"},
    ownerDocument,
    getBoundingClientRect: notTheLayer,
    querySelector: notTheLayer,
    querySelectorAll: notTheLayer,
    addEventListener: notTheLayer,
    removeEventListener: notTheLayer
  }

  return layer
}

function mountCanvas(layer) {
  const pushed = []
  const pushedToView = []
  const handlers = {}
  const hook = Object.assign(Object.create(Canvas), {
    el: layer.hook,
    pushEventTo: (target, event, payload) => pushed.push({target, event, payload}),
    pushEvent: (event, payload) => pushedToView.push({event, payload}),
    handleEvent: (event, fn) => (handlers[event] = fn)
  })
  hook.mounted()
  return {hook, pushed, pushedToView, handlers}
}

function mountBridge(el, reply) {
  const events = []
  const hook = Object.assign(Object.create(IframeBridge), {
    el,
    pushEvent: (event, payload, onReply) => {
      events.push({event, payload})
      if (event === "frame_handshake" && onReply) onReply(reply)
    }
  })
  hook.mounted()
  return {hook, events}
}

// What a canvas frame is told through its bridge, recorded on its element.
function told(frame) {
  const seen = []
  frame.addEventListener(TO_CANVAS_EVENT, (event) => seen.push(event.detail))
  return seen
}

// A frame drawn in its wrapper, a canvas's or an app's, whose bridge is
// answered `reply` for its handshake: the window posts, the view's events,
// and once loaded its end of the port and every message heard there.
function connectBridge({reply, state = "live", frame, app = false}) {
  const el = canvasFrame(frame, undefined, state)
  if (app) delete el.dataset.frameKind
  const posted = []
  el.contentWindow = {postMessage: (data, origin, transfer) => posted.push({data, origin, transfer})}
  const {hook, events} = mountBridge(el, reply)
  const heard = []
  let port = null
  const load = () => {
    el.dispatchEvent(new Event("load"))
    if (posted.length > 0 && port === null) {
      port = posted[0].transfer[0]
      port.onmessage = (event) => heard.push(event.data)
    }
    return port
  }
  const close = () => {
    hook.destroyed()
    port?.close()
  }
  return {el, hook, events, posted, heard, load, close}
}

// Post `message` from the frame's end of the port and wait until the
// bridge has forwarded or dropped it: a person's verb with another element
// focused is held for the frame's focus first, so the wait outlasts that.
async function send(bridge, port, message) {
  const before = bridge.hook.dropped + bridge.events.length
  port.postMessage(message)
  await eventually(() => bridge.hook.dropped + bridge.events.length > before, {tries: 200})
}

const forwarded = (events) => events.filter(({event}) => event === "frame_verb").map(({payload}) => payload.message)

// The shell's document as the bridge reads it: its active element, and
// every listener anything adds to it, by type.
let documentListeners
function shellDocument() {
  documentListeners = []
  globalThis.window.document = {
    activeElement: null,
    addEventListener: (type) => documentListeners.push(type)
  }
}

// The shell document's transient activation: active, inactive, or a
// browser with no such API; and its active element.
function activation(state) {
  if (state === "absent") delete globalThis.window.navigator
  else globalThis.window.navigator = {userActivation: {isActive: state === "active"}}
}
const focus = (element) => (globalThis.window.document.activeElement = element)

// An input of the person's in the frame, as the bridge reads one: the page
// holding activation, with the frame its active element. That a person's
// click in the frame gives the page exactly that is the browser's, shown by
// the canvas proof's app_over_canvas step.
function input(el) {
  activation("active")
  focus(el)
}

// An input the shell's own page hears: a press in its chrome.
const chromePress = () => listeners.pointerdown({type: "pointerdown"})

const stateEvent = (state) => new CustomEvent(FRAME_STATE_EVENT, {detail: {state}})

// The frame live and shown with the socket up, then put in `standing`:
// hidden (frozen, its wrapper not shown, as the layer holds a canvas it
// does not show) or disconnected (the view's socket down).
function stand(el, standing) {
  el.dispatchEvent(stateEvent("reconnected"))
  el.dispatchEvent(stateEvent("live"))
  el.wrapper.dataset.canvasShown = "true"
  if (standing === "hidden") {
    el.dispatchEvent(stateEvent("frozen"))
    el.wrapper.dataset.canvasShown = "false"
  }
  if (standing === "disconnected") el.dispatchEvent(stateEvent("disconnected"))
}

// A pointer event on the edge strip, or elsewhere in the canvas layer.
function pointer(type, {x, y, pointerId = 1, onStrip = true, inside, capture = () => {}}) {
  const event = new Event(type)
  const strip = {setPointerCapture: capture}
  event.pointerId = pointerId
  event.clientX = x
  event.clientY = y
  Object.defineProperty(event, "target", {
    value: {
      closest(selector) {
        if (selector === "#canvas-shelf") return onStrip ? strip : null
        return selector.split(",").map((tag) => tag.trim()).includes(inside) ? {} : null
      }
    }
  })
  return event
}

describe("the posture report", () => {
  test("is desk on a wide viewport, sent to the canvas from the hook's own element on mount", () => {
    const el = canvasElement()
    const {pushed} = mountCanvas(el)
    assert.deepEqual(pushed, [{target: el.hook, event: "posture", payload: {posture: "desk"}}])
  })

  test("is sent again only when the posture changes", () => {
    const {pushed} = mountCanvas(canvasElement())

    globalThis.window.innerWidth = 1100
    listeners.resize()
    globalThis.window.innerWidth = 600
    listeners.resize()
    globalThis.window.innerWidth = 500
    listeners.resize()

    assert.deepEqual(
      pushed.map(({payload}) => payload.posture),
      ["desk", "hand"]
    )
  })

  test("is not sent while the socket is down, and is sent again when it is back", () => {
    const {hook, pushed} = mountCanvas(canvasElement())
    hook.disconnected()

    globalThis.window.innerWidth = 600
    listeners.resize()
    assert.equal(pushed.length, 1)

    hook.reconnected()
    assert.deepEqual(pushed.at(-1).payload, {posture: "hand"})
  })
})

describe("a canvas opened after the hook mounted", () => {
  test("hears its posture and what covers it once the frames' container changes, and again when a window settles", () => {
    let observed = null
    globalThis.MutationObserver = class {
      constructor(callback) {
        this.callback = callback
      }
      observe(target, options) {
        observed = {target, options, callback: this.callback}
      }
      disconnect() {
        observed = null
      }
    }
    globalThis.requestAnimationFrame = (fn) => fn()
    try {
      const frames = []
      const containers = []
      const layer = canvasElement({frames, containers})
      layer.framesHost = {id: "canvas-frames"}
      const {hook} = mountCanvas(layer)
      assert.equal(observed.target, layer.framesHost)
      assert.deepEqual(observed.options.attributeFilter, ["style", "class", "data-canvas-shown", "data-canvas-place"])

      // The canvas's frame arrives with the shell's patch: told nothing yet.
      const frame = canvasFrame(FRAME)
      const seen = told(frame)
      frames.push(frame)
      assert.deepEqual(seen, [])

      observed.callback([])
      assert.deepEqual(seen, [
        {verb: "posture", args: {posture: "desk"}},
        {verb: "covered", args: {rects: []}}
      ])

      // A window settles over it: told what it covers, and only that.
      containers.push(container("window", true, {x: 100, y: 50, width: 300, height: 200}))
      observed.callback([])
      assert.deepEqual(seen.slice(2), [{verb: "covered", args: {rects: [{x: 100, y: 50, width: 300, height: 200}]}}])

      // Nothing changed: nothing told again.
      observed.callback([])
      assert.equal(seen.length, 3)

      hook.destroyed()
      assert.equal(observed, null, "the watch ends with the hook")
    } finally {
      delete globalThis.MutationObserver
      delete globalThis.requestAnimationFrame
    }
  })
})

describe("the frames' container changing size with no window resize", () => {
  test("every canvas hears again what covers it", () => {
    let sized = null
    globalThis.MutationObserver = class {
      observe() {}
      disconnect() {}
    }
    globalThis.ResizeObserver = class {
      constructor(callback) {
        this.callback = callback
      }
      observe(target) {
        sized = {target, callback: this.callback}
      }
      disconnect() {
        sized = null
      }
    }
    globalThis.requestAnimationFrame = (fn) => fn()
    try {
      const canvasBox = {x: 0, y: 0, width: 1024, height: 768}
      const windowBox = {x: 600, y: 50, width: 300, height: 200}
      const frame = canvasFrame(FRAME, canvasBox)
      const layer = canvasElement({frames: [frame], containers: [container("window", true, windowBox)]})
      layer.framesHost = {id: "canvas-frames"}
      const seen = told(frame)
      const {hook} = mountCanvas(layer)
      assert.equal(sized.target, layer.framesHost)
      assert.deepEqual(seen.at(-1), {verb: "covered", args: {rects: [{x: 600, y: 50, width: 300, height: 200}]}})

      // Aqua's panel docked: the container narrows, its frames with it.
      Object.assign(canvasBox, {width: 700})
      Object.assign(windowBox, {x: 410, width: 205})
      sized.callback([])
      assert.deepEqual(seen.at(-1), {verb: "covered", args: {rects: [{x: 410, y: 50, width: 205, height: 200}]}})

      hook.destroyed()
      assert.equal(sized, null, "the watch ends with the hook")
    } finally {
      delete globalThis.MutationObserver
      delete globalThis.ResizeObserver
      delete globalThis.requestAnimationFrame
    }
  })
})

describe("the hook's element", () => {
  test("the layer is read from the hook's parent, and pushes go from the hook's own element", () => {
    const frame = canvasFrame(FRAME)
    const seen = told(frame)
    const layer = canvasElement({id: "layer-x", frames: [frame]})
    const {hook, pushed, pushedToView} = mountCanvas(layer)

    // The layer's frames are told; the posture goes from the hook's element.
    assert.deepEqual(seen[0], {verb: "posture", args: {posture: "desk"}})
    assert.deepEqual(pushed, [{target: layer.hook, event: "posture", payload: {posture: "desk"}}])

    // The pointer is read on the layer.
    layer.dispatch(pointer("pointerdown", {x: 400, y: 760}))
    layer.dispatch(pointer("pointerup", {x: 300, y: 765}))
    assert.deepEqual(pushedToView, [{event: "switch_canvas", payload: {direction: "next"}}])

    // The connection is marked in the layer's status host.
    hook.disconnected()
    assert.equal(layer.marker.dataset.canvasConnection, "disconnected")

    hook.destroyed()
    layer.dispatch(pointer("pointerdown", {x: 400, y: 760}))
    layer.dispatch(pointer("pointerup", {x: 300, y: 765}))
    assert.equal(pushedToView.length, 1)
  })
})

describe("what a canvas frame is told", () => {
  test("its posture and what the shown windows cover of it, each when it changes; a tile or a full app is never reported", () => {
    const frame = canvasFrame(FRAME, {x: 0, y: 40, width: 1000, height: 600})
    const seen = told(frame)
    const column = container("window", true, {x: 700, y: 52, width: 288, height: 576})
    const hidden = container("window", false, {x: 0, y: 40, width: 100, height: 100})
    const tile = container("tile", true, {x: 0, y: 40, width: 200, height: 600})
    const full = container("full", true, {x: 0, y: 0, width: 1000, height: 700})
    const el = canvasElement({frames: [frame], containers: [column, hidden, tile, full]})

    const {hook} = mountCanvas(el)
    assert.deepEqual(seen, [
      {verb: "posture", args: {posture: "desk"}},
      {verb: "covered", args: {rects: [{x: 700, y: 12, width: 288, height: 576}]}}
    ])

    // Nothing moved: nothing is told again.
    hook.updated()
    assert.equal(seen.length, 2)

    // The window closed; the hand posture.
    column.shown = false
    globalThis.window.innerWidth = 600
    listeners.resize()
    assert.deepEqual(seen.slice(2), [
      {verb: "posture", args: {posture: "hand"}},
      {verb: "covered", args: {rects: []}}
    ])
  })

  test("the tinctures the shell names reach only the canvas frame it names", () => {
    const frame = canvasFrame(FRAME)
    const app = frameElement(OTHER)
    const seen = told(frame)
    const elsewhere = told(app)
    const {handlers} = mountCanvas(canvasElement({frames: [frame, app]}))
    const tinctures = [{ref: "t:local.vault", name: "vault"}]

    seen.splice(0)
    handlers.canvas_installed({frame: FRAME, tinctures})
    handlers.canvas_installed({frame: OTHER, tinctures})
    handlers.canvas_installed({frame: FRAME, tinctures: "all"})
    handlers.canvas_installed(null)

    assert.deepEqual(seen, [{verb: "installed", args: {tinctures}}])
    assert.deepEqual(elsewhere, [])
  })

  test("a canvas's answers reach only the canvas frame they name, an open's and a request's any frame they name, and only answers", () => {
    const frame = canvasFrame(FRAME)
    const app = frameElement(OTHER)
    const seen = told(frame)
    const elsewhere = told(app)
    const {handlers} = mountCanvas(canvasElement({frames: [frame, app]}))
    const card = {call: 1, outcome: "accepted"}
    const prefs = {call: 2, outcome: "saved", document: {}, revision: 1}
    const requested = {call: 3, request: "req_9fKd02LmQpZx7Yt1Rw5sVa"}
    const decided = {call: 3, outcome: "approved"}
    const opened = {call: 4, outcome: "opened"}

    seen.splice(0)
    handlers.canvas_answer({frame: OTHER, verb: "opened", args: opened})
    handlers.canvas_answer({frame: FRAME, verb: "opened", args: opened})
    handlers.canvas_answer({frame: FRAME, verb: "card", args: card})
    handlers.canvas_answer({frame: OTHER, verb: "card", args: card})
    handlers.canvas_answer({frame: OTHER, verb: "prefs", args: prefs})
    handlers.canvas_answer({frame: OTHER, verb: "requested", args: requested})
    handlers.canvas_answer({frame: OTHER, verb: "decided", args: decided})
    handlers.canvas_answer({frame: FRAME, verb: "decided", args: decided})
    handlers.canvas_answer({frame: OTHER, verb: "subject", args: {kind: "run", id: "exec_1"}})
    handlers.canvas_answer({frame: FRAME, verb: "installed", args: {tinctures: []}})
    handlers.canvas_answer(null)

    assert.deepEqual(seen, [
      {verb: "opened", args: opened},
      {verb: "card", args: card},
      {verb: "decided", args: decided}
    ])
    assert.deepEqual(elsewhere, [
      {verb: "opened", args: opened},
      {verb: "requested", args: requested},
      {verb: "decided", args: decided}
    ])
  })
})

describe("moving between threads", () => {
  test("Ctrl+Alt+ArrowLeft and ArrowRight ask the shell for the previous and the next thread", () => {
    const {hook, pushedToView} = mountCanvas(canvasElement())
    const press = (keys) => {
      let prevented = false
      listeners.keydown({...keys, preventDefault: () => (prevented = true)})
      return prevented
    }

    assert.equal(press({key: "ArrowLeft", ctrlKey: true, altKey: true}), true)
    assert.equal(press({key: "ArrowRight", ctrlKey: true, altKey: true}), true)
    assert.equal(press({key: "ArrowRight", ctrlKey: true, altKey: false}), false)
    assert.equal(press({key: "ArrowRight", ctrlKey: true, altKey: true, shiftKey: true}), false)
    // With no active app, ArrowUp is the canvas's key and asks nothing.
    assert.equal(press({key: "ArrowUp", ctrlKey: true, altKey: true}), true)

    assert.deepEqual(pushedToView, [
      {event: "switch_canvas", payload: {direction: "previous"}},
      {event: "switch_canvas", payload: {direction: "next"}}
    ])

    hook.disconnected()
    press({key: "ArrowLeft", ctrlKey: true, altKey: true})
    assert.equal(pushedToView.length, 2)
  })

  test("a horizontal swipe on the shelf asks for the next thread leftward and the previous rightward", () => {
    const el = canvasElement()
    const {hook, pushedToView} = mountCanvas(el)

    el.dispatch(pointer("pointerdown", {x: 400, y: 760}))
    el.dispatch(pointer("pointerup", {x: 300, y: 765}))
    el.dispatch(pointer("pointerdown", {x: 300, y: 760}))
    el.dispatch(pointer("pointerup", {x: 360, y: 760}))

    // Too short, too steep, begun off the strip, or another pointer's end.
    el.dispatch(pointer("pointerdown", {x: 300, y: 760}))
    el.dispatch(pointer("pointerup", {x: 260, y: 760}))
    el.dispatch(pointer("pointerdown", {x: 300, y: 760}))
    el.dispatch(pointer("pointerup", {x: 220, y: 660}))
    el.dispatch(pointer("pointerdown", {x: 300, y: 300, onStrip: false}))
    el.dispatch(pointer("pointerup", {x: 100, y: 300}))
    el.dispatch(pointer("pointerdown", {x: 300, y: 760, pointerId: 1}))
    el.dispatch(pointer("pointerup", {x: 100, y: 760, pointerId: 2}))

    assert.deepEqual(pushedToView, [
      {event: "switch_canvas", payload: {direction: "next"}},
      {event: "switch_canvas", payload: {direction: "previous"}}
    ])

    hook.destroyed()
    el.dispatch(pointer("pointerdown", {x: 400, y: 760}))
    el.dispatch(pointer("pointerup", {x: 300, y: 760}))
    assert.equal(pushedToView.length, 2)
  })

  for (const [name, inside] of [["button", "button"], ["link", "a"]]) {
    test(`a press inside a shelf ${name} keeps its click`, () => {
      const el = canvasElement()
      mountCanvas(el)

      const captured = []
      el.dispatch(pointer("pointerdown", {x: 400, y: 760, inside, capture: (id) => captured.push(id)}))

      assert.deepEqual(captured, [])
    })
  }
})

describe("frame signals", () => {
  test("a frame_state signal reaches only the frame it names", () => {
    const frame = frameElement(FRAME)
    const other = frameElement(OTHER)
    const seen = []
    frame.addEventListener(FRAME_STATE_EVENT, (event) => seen.push([FRAME, event.detail.state]))
    other.addEventListener(FRAME_STATE_EVENT, (event) => seen.push([OTHER, event.detail.state]))

    const {handlers} = mountCanvas(canvasElement({frames: [frame, other]}))
    handlers.frame_state({frame: FRAME, state: "frozen"})
    handlers.frame_state({frame: OTHER, state: "melted"})
    handlers.frame_state({frame: "short", state: "live"})
    handlers.frame_state(null)

    assert.deepEqual(seen, [[FRAME, "frozen"]])
  })

  test("a frozen frame is inert and its verbs are dropped; live again, they pass", () => {
    const frame = frameElement(FRAME)
    const {hook: bridge, events} = mountBridge(frame)
    const {handlers} = mountCanvas(canvasElement({frames: [frame]}))
    const ready = {v: 1, verb: "ready", frame: FRAME, args: {}}

    handlers.frame_state({frame: FRAME, state: "frozen"})
    assert.equal(frame.inert, true)
    bridge._receive(ready)
    assert.deepEqual(events, [])
    assert.equal(frame.dataset.dropped, "1")

    handlers.frame_state({frame: FRAME, state: "live"})
    assert.equal(frame.inert, false)
    bridge._receive(ready)
    assert.deepEqual(events, [{event: "frame_verb", payload: {frame: FRAME, message: ready}}])
    bridge.destroyed()
  })

  test("a frame rendered frozen starts inert", () => {
    const frame = frameElement(FRAME, "frozen")
    const {hook: bridge, events} = mountBridge(frame)

    assert.equal(frame.inert, true)
    bridge._receive({v: 1, verb: "ready", frame: FRAME, args: {}})
    assert.deepEqual(events, [])
    bridge.destroyed()
  })

  test("while the socket is down no frame acts, live or not", () => {
    const frame = frameElement(FRAME)
    const {hook: bridge, events} = mountBridge(frame)
    const {hook: canvas} = mountCanvas(canvasElement({frames: [frame]}))
    const ready = {v: 1, verb: "ready", frame: FRAME, args: {}}

    canvas.disconnected()
    assert.equal(frame.inert, true)
    bridge._receive(ready)
    assert.deepEqual(events, [])

    canvas.reconnected()
    assert.equal(frame.inert, false)
    bridge._receive(ready)
    assert.equal(events.length, 1)
    bridge.destroyed()
  })
})

describe("a canvas frame's bridge", () => {
  const {handshake: HANDSHAKES, to_frame: TO_FRAME} = fixture.canvas
  const [{frame: CANVAS, reply: LIVE}] = HANDSHAKES.valid
  const VALIDATION = HANDSHAKES.valid.find(({reply}) => reply.canvas.mode === "validation").reply
  const OPEN = {ref: "t:local.vault", call: 1}
  const ASK = {widget: "runs"}
  const SETTINGS = {page: "schedules"}

  const connect = ({reply = LIVE, state = "live", frame = CANVAS} = {}) => connectBridge({reply, state, frame})

  beforeEach(shellDocument)

  test("each handshake reply the fixture takes is handed over: the port, the canvas message, the credential", async () => {
    for (const {frame, reply} of HANDSHAKES.valid) {
      const bridge = connect({reply, frame})
      const port = bridge.load()
      try {
        assert.deepEqual(bridge.events, [{event: "frame_handshake", payload: {frame}}])
        assert.equal(bridge.posted.length, 1)
        assert.deepEqual(bridge.posted[0].data, {v: 1, type: HANDSHAKE, frame})
        assert.equal(bridge.posted[0].origin, "*")
        assert.ok(!JSON.stringify(bridge.posted[0].data).includes(reply.credential))

        await eventually(() => bridge.heard.length === 3)
        const canvasMessage = TO_FRAME.valid.find(
          ({message}) => message.verb === "canvas" && JSON.stringify(message.args) === JSON.stringify(reply.canvas)
        ).message
        assert.deepEqual(bridge.heard, [
          canvasMessage,
          {v: 1, type: CREDENTIAL, frame, credential: reply.credential},
          {v: 1, verb: "state", frame, args: {state: "live"}}
        ])
      } finally {
        bridge.close()
        port.close()
      }
    }
  })

  test("a reply the fixture refuses, or one with no canvas, hands nothing over", () => {
    const replies = [
      ...HANDSHAKES.invalid.map(({reply}) => reply),
      {credential: LIVE.credential},
      {error: "no_credential"}
    ]
    for (const reply of replies) {
      const bridge = connect({reply})
      bridge.load()
      assert.equal(bridge.posted.length, 0, JSON.stringify(reply).slice(0, 80))
      assert.equal(bridge.hook._port, null)
      bridge.close()
    }
  })

  test("what the shell told it before the handshake follows it, the latest of each, and each change after", async () => {
    const bridge = connect({state: "frozen"})
    const {el} = bridge
    const tell = (verb, args) => el.dispatchEvent(new CustomEvent(TO_CANVAS_EVENT, {detail: {verb, args}}))
    const installed = TO_FRAME.valid.find(({message}) => message.verb === "installed").message.args

    tell("posture", {posture: "desk"})
    tell("posture", {posture: "hand"})
    tell("installed", installed)
    // Refused by the wire: never held, never posted.
    tell("posture", {posture: "lap"})
    tell("canvas", LIVE.canvas)
    const port = bridge.load()

    try {
      await eventually(() => bridge.heard.length === 5)
      assert.deepEqual(bridge.heard.slice(2), [
        {v: 1, verb: "posture", frame: CANVAS, args: {posture: "hand"}},
        {v: 1, verb: "installed", frame: CANVAS, args: installed},
        {v: 1, verb: "state", frame: CANVAS, args: {state: "frozen"}}
      ])

      tell("covered", {rects: []})
      el.dispatchEvent(stateEvent("live"))
      el.dispatchEvent(stateEvent("disconnected"))
      await eventually(() => bridge.heard.length === 7)
      await new Promise((resolve) => setTimeout(resolve, 20))
      assert.deepEqual(bridge.heard.slice(5), [
        {v: 1, verb: "covered", frame: CANVAS, args: {rects: []}},
        {v: 1, verb: "state", frame: CANVAS, args: {state: "live"}}
      ])
      assert.ok(bridge.heard.every((message) => message.type === CREDENTIAL || decodeToFrame(message).ok))
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("a person's verb reaches the view only under the shell's activation with the frame focused, live and shown", async () => {
    const bridge = connect()
    const port = bridge.load()
    // No activation spent: each verb is judged on its own here.
    bridge.hook.lifespan = 0
    const other = {id: "another element"}
    const asks = [
      {v: 1, verb: "open", frame: CANVAS, args: OPEN},
      {v: 1, verb: "ask", frame: CANVAS, args: ASK},
      {v: 1, verb: "settings", frame: CANVAS, args: SETTINGS}
    ]
    // An open's call is used once: each one sent carries the next.
    let call = 0
    const fresh = (message) => (message.verb === "open" ? {...message, args: {...message.args, call: ++call}} : message)
    const sent = []

    try {
      for (const state of ["active", "inactive", "absent"]) {
        for (const focused of ["frame", "other"]) {
          for (const standing of ["live", "hidden", "disconnected"]) {
            for (const ask of asks) {
              const message = fresh(ask)
              activation(state)
              focus(focused === "frame" ? bridge.el : other)
              stand(bridge.el, standing)
              const before = forwarded(bridge.events).length
              await send(bridge, port, message)

              const expected = state === "active" && focused === "frame" && standing === "live" ? 1 : 0
              assert.equal(
                forwarded(bridge.events).length - before,
                expected,
                `${message.verb}: activation ${state}, ${focused} focused, ${standing}`
              )
              if (expected === 1) sent.push(message)
            }
          }
        }
      }
      // The one combination that forwards, for each verb, and nothing else.
      assert.deepEqual(forwarded(bridge.events), sent)
      // Each carries the ordinal of the input it came with, rising.
      const inputs = bridge.events.filter(({event}) => event === "frame_verb").map(({payload}) => payload.input)
      assert.deepEqual(inputs, [1, 2, 3])
      // The bridge hears the shell page's own inputs on its window, never a
      // message there, and nothing on its document.
      assert.deepEqual(documentListeners, [])
      assert.deepEqual(Object.keys(listeners).sort(), ["keydown", "pointerdown", "pointerup", "touchend"])
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("a person's verb that reaches the shell before the focus its press gave the frame waits for it: forwarded once the frame is the active element, dropped when it never is", async () => {
    const bridge = connect()
    const port = bridge.load()
    bridge.hook.lifespan = 0
    const open = (call) => ({v: 1, verb: "open", frame: CANVAS, args: {ref: "t:local.vault", call}})
    const answered = () => bridge.heard.slice(3)

    try {
      await eventually(() => bridge.heard.length === 3)

      // A tap in the frame: the page holds activation, and the verb its
      // click sent reaches the shell while the shell's composer is still
      // its active element. Held: neither forwarded nor dropped.
      activation("active")
      focus({id: "the composer"})
      port.postMessage(open(1))
      await new Promise((resolve) => setTimeout(resolve, 40)) // sleep-ok: the verb is held, and no event marks that
      assert.deepEqual(forwarded(bridge.events), [])
      assert.equal(bridge.hook.dropped, 0)
      assert.deepEqual(answered(), [])

      // The shell learns of the focus: the held verb goes, once, as the input's.
      focus(bridge.el)
      await eventually(() => forwarded(bridge.events).length === 1)
      assert.deepEqual(forwarded(bridge.events), [open(1)])
      assert.deepEqual(
        bridge.events.filter(({event}) => event === "frame_verb").map(({payload}) => payload.input),
        [1]
      )

      // A tap in another frame, which keeps the shell's focus: this frame's
      // verb is dropped once the wait is over, told it did not run.
      focus({tagName: "IFRAME", id: "another frame"})
      const started = Date.now()
      port.postMessage(open(2))
      await eventually(() => bridge.hook.dropped === 1, {tries: 200})
      assert.ok(Date.now() - started >= FOCUS_WAIT_MS)
      await eventually(() => answered().length === 1)
      assert.deepEqual(answered(), [
        {v: 1, verb: "opened", frame: CANVAS, args: {call: 2, outcome: "cancelled"}}
      ])

      // Held, and hidden before the focus comes: dropped, never forwarded.
      focus({id: "the composer"})
      port.postMessage(open(3))
      await new Promise((resolve) => setTimeout(resolve, 40)) // sleep-ok: the verb is held, and no event marks that
      stand(bridge.el, "hidden")
      focus(bridge.el)
      await eventually(() => bridge.hook.dropped === 2)
      assert.deepEqual(forwarded(bridge.events), [open(1)])
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("a verb within the activation's lifespan of the previous spend is dropped at once, too_soon, and one after it is forwarded", async () => {
    const bridge = connect()
    const port = bridge.load()
    bridge.hook.lifespan = 200
    const open = (call) => ({v: 1, verb: "open", frame: CANVAS, args: {ref: "t:local.vault", call}})
    const answered = () => bridge.heard.slice(3)

    try {
      await eventually(() => bridge.heard.length === 3)
      input(bridge.el)
      await send(bridge, port, open(1))
      assert.deepEqual(forwarded(bridge.events), [open(1)])

      // A second open, a write and a third open inside the lifespan of the
      // first's spend, the page still holding activation: each dropped at
      // once and told so, and nothing goes later on its own.
      await send(bridge, port, open(2))
      await send(bridge, port, {v: 1, verb: "prefs", frame: CANVAS, args: {document: {}, call: 3}})
      await send(bridge, port, open(5))
      assert.equal(bridge.hook.dropped, 3)
      await eventually(() => answered().length === 3)
      assert.deepEqual(answered(), [
        {v: 1, verb: "opened", frame: CANVAS, args: {call: 2, outcome: "cancelled", reason: "too_soon"}},
        {v: 1, verb: "prefs", frame: CANVAS, args: {call: 3, outcome: "cancelled", reason: "too_soon", ...LIVE.canvas.prefs}},
        {v: 1, verb: "opened", frame: CANVAS, args: {call: 5, outcome: "cancelled", reason: "too_soon"}}
      ])
      await new Promise((resolve) => setTimeout(resolve, 260))
      assert.deepEqual(forwarded(bridge.events), [open(1)])

      // Past the lifespan, the next input's verb goes, as the next input.
      input(bridge.el)
      await send(bridge, port, open(6))
      assert.deepEqual(forwarded(bridge.events), [open(1), open(6)])
      assert.deepEqual(
        bridge.events.filter(({event}) => event === "frame_verb").map(({payload}) => payload.input),
        [1, 2]
      )
      assert.equal(answered().length, 3)
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("a press in the chrome followed by the frame focusing itself passes nothing: its verb is dropped at once", async () => {
    const bridge = connect()
    const port = bridge.load()
    bridge.hook.lifespan = 200
    const ask = {v: 1, verb: "ask", frame: CANVAS, args: ASK}

    try {
      // The person presses the chrome; the frame takes focus itself and
      // sends a verb inside that press's activation.
      activation("active")
      chromePress()
      focus(bridge.el)
      await send(bridge, port, ask)
      assert.equal(bridge.hook.dropped, 1)

      // A press in the frame right after another press in the chrome too.
      await new Promise((resolve) => setTimeout(resolve, 220))
      input(bridge.el)
      chromePress()
      await send(bridge, port, ask)
      assert.equal(bridge.hook.dropped, 2)

      assert.deepEqual(forwarded(bridge.events), [])
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("a bridge mounted under activation the page already holds counts it spent: the frame focusing itself passes nothing, a fresh input does", async () => {
    // The chrome's input that opened the frame holds the page's activation
    // as its bridge mounts.
    activation("active")
    const bridge = connect()
    const port = bridge.load()
    bridge.hook.lifespan = 200
    const ask = {v: 1, verb: "ask", frame: CANVAS, args: ASK}

    try {
      focus(bridge.el)
      await send(bridge, port, ask)
      assert.equal(bridge.hook.dropped, 1)
      assert.deepEqual(forwarded(bridge.events), [])

      // A fresh input of the person's past the lifespan carries the next.
      await new Promise((resolve) => setTimeout(resolve, 220))
      input(bridge.el)
      await send(bridge, port, ask)
      assert.deepEqual(forwarded(bridge.events), [ask])
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("a write or an open dropped for want of input is told it did not run, naming no reason; the shell's answers are posted once", async () => {
    const bridge = connect()
    const {el} = bridge
    const tell = (verb, args) => el.dispatchEvent(new CustomEvent(TO_CANVAS_EVENT, {detail: {verb, args}}))
    const accepted = {call: 4, outcome: "accepted"}

    // An answer before the handshake is held for nothing.
    tell("card", accepted)
    const port = bridge.load()

    try {
      await eventually(() => bridge.heard.length === 3)
      activation("inactive")
      await send(bridge, port, {v: 1, verb: "prefs", frame: CANVAS, args: {document: {widgets: {}}, call: 2}})
      // An open with the page holding activation but another element its
      // active element for the whole of the wait for the frame's focus.
      activation("active")
      focus({id: "another element"})
      await send(bridge, port, {v: 1, verb: "open", frame: CANVAS, args: {ref: "t:local.vault", call: 3}})
      await eventually(() => bridge.heard.length === 5)
      assert.equal(bridge.hook.dropped, 2)
      assert.deepEqual(forwarded(bridge.events), [])
      // Each told it did not run under the call it was sent with.
      assert.deepEqual(bridge.heard.slice(3), [
        {v: 1, verb: "prefs", frame: CANVAS, args: {call: 2, outcome: "cancelled", ...LIVE.canvas.prefs}},
        {v: 1, verb: "opened", frame: CANVAS, args: {call: 3, outcome: "cancelled"}}
      ])

      // The shell's answer, once; a write's answer moves what the bridge
      // holds for the next one it answers itself.
      tell("card", accepted)
      const saved = {call: 5, outcome: "saved", document: {widgets: {runs: {on: false}}, canvas: {}}, revision: 9}
      tell("prefs", saved)
      await send(bridge, port, {v: 1, verb: "prefs", frame: CANVAS, args: {document: {}, call: 6}})
      await eventually(() => bridge.heard.length === 8)
      assert.deepEqual(bridge.heard.slice(5), [
        {v: 1, verb: "card", frame: CANVAS, args: accepted},
        {v: 1, verb: "prefs", frame: CANVAS, args: saved},
        {v: 1, verb: "prefs", frame: CANVAS, args: {...saved, call: 6, outcome: "cancelled"}}
      ])
      assert.ok(bridge.heard.every((message) => message.type === CREDENTIAL || decodeToFrame(message).ok))
    } finally {
      bridge.close()
      port.close()
    }
  })

  // A canvas page on the SDK behind its bridge: the frame's window hands
  // the handshake to the client, and `port()` is the page's own end of the
  // port, on which a script of the page's posts what it likes.
  async function connectPage() {
    const el = canvasFrame(CANVAS)
    const win = frameWindow()
    const {api, onWindowMessage} = createClient({win, fetchFn: fetch, base: "http://127.0.0.1/"})
    let port = null
    el.contentWindow = {
      postMessage: (data, _origin, transfer) => {
        port = transfer[0]
        onWindowMessage({source: win.parent, data, ports: transfer})
      }
    }
    const {hook, events} = mountBridge(el, LIVE)
    el.dispatchEvent(new Event("load"))
    await eventually(() => api.canvas !== null)
    const tell = (verb, args) => el.dispatchEvent(new CustomEvent(TO_CANVAS_EVENT, {detail: {verb, args}}))
    const close = () => {
      hook.destroyed()
      port?.close()
    }
    return {el, api, hook, events, port: () => port, tell, close}
  }

  // Post `message` as a script on the page would, and wait until the
  // bridge has forwarded or dropped it and anything it would answer has had
  // its turn.
  async function forge(page, message) {
    const before = page.hook.dropped + page.events.length
    page.port().postMessage(message)
    await eventually(() => page.hook.dropped + page.events.length > before)
    await new Promise((resolve) => setTimeout(resolve, 20))
  }

  test("duplicate page call cannot cancel a pending real open", async () => {
    const page = await connectPage()
    page.hook.lifespan = 0

    try {
      input(page.el)
      let settled
      const opening = page.api.open("t:local.vault").then((answer) => (settled = answer))
      await eventually(() => forwarded(page.events).length === 1)
      const [message] = forwarded(page.events)

      // The page posts the open again: under no input, and under one.
      activation("inactive")
      await forge(page, message)
      assert.equal(settled, undefined)
      input(page.el)
      await forge(page, message)
      assert.equal(forwarded(page.events).length, 1)

      page.tell("opened", {call: message.args.call, outcome: "opened"})
      assert.deepEqual({...(await opening)}, {outcome: "opened"})
    } finally {
      page.close()
    }
  })

  test("forged page open with pending write call cannot settle that write", async () => {
    const page = await connectPage()

    try {
      input(page.el)
      let settled
      const writing = page.api.prefs({widgets: {runs: {on: false}}}).then((answer) => (settled = answer))
      await eventually(() => forwarded(page.events).length === 1)
      const [{args: {call}}] = forwarded(page.events)

      activation("inactive")
      await forge(page, {v: 1, verb: "open", frame: CANVAS, args: {ref: "t:local.vault", call}})
      assert.equal(settled, undefined)

      const document = {widgets: {runs: {on: false}}, canvas: {}}
      page.tell("prefs", {call, outcome: "saved", document, revision: 1})
      assert.deepEqual({...(await writing)}, {outcome: "saved", document, revision: 1})
    } finally {
      page.close()
    }
  })

  test("a canvas covered by an inert layer, or not shown, acts on nothing however it is pressed", async () => {
    const bridge = connect()
    const port = bridge.load()
    bridge.hook.lifespan = 0
    const ask = {v: 1, verb: "ask", frame: CANVAS, args: ASK}
    const settings = {v: 1, verb: "settings", frame: CANVAS, args: SETTINGS}

    try {
      input(bridge.el)
      bridge.el.wrapper.inert = true
      await send(bridge, port, ask)
      await send(bridge, port, settings)
      bridge.el.wrapper.inert = false
      bridge.el.wrapper.dataset.canvasShown = "false"
      await send(bridge, port, ask)
      await send(bridge, port, settings)
      assert.equal(forwarded(bridge.events).length, 0)

      // The positive control: shown and not inert, the same ask and settings pass.
      bridge.el.wrapper.dataset.canvasShown = "true"
      await send(bridge, port, ask)
      await send(bridge, port, settings)
      assert.deepEqual(forwarded(bridge.events), [ask, settings])
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("ready and failed need no press; close, title, credential and anything undecodable are dropped", async () => {
    const bridge = connect()
    const port = bridge.load()
    const passes = [
      {v: 1, verb: "ready", frame: CANVAS, args: {}},
      {v: 1, verb: "failed", frame: CANVAS, args: {stage: "load"}},
      {v: 1, verb: "failed", frame: CANVAS, args: {stage: "runtime"}}
    ]
    const dropped = [
      {v: 1, verb: "close", frame: CANVAS, args: {}},
      {v: 1, verb: "title", frame: CANVAS, args: {title: "Mine"}},
      {v: 1, verb: "credential", frame: CANVAS, args: {name: "weather-api"}},
      {v: 1, verb: "ready", frame: "frm_00aa11bb22", args: {}},
      {v: 1, verb: "posture", frame: CANVAS, args: {posture: "desk"}},
      ...fixture.shell_invalid.map(({message}) => ({...message, frame: CANVAS}))
    ]

    try {
      activation("inactive")
      for (const message of [...passes, ...dropped]) await send(bridge, port, message)
      assert.deepEqual(forwarded(bridge.events), passes)
      assert.equal(bridge.hook.dropped, dropped.length)
      assert.equal(bridge.el.dataset.dropped, String(dropped.length))
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("ready and failed reach the view shown or hidden, and are dropped only while the socket is down", async () => {
    const bridge = connect()
    const port = bridge.load()
    const reports = [
      {v: 1, verb: "ready", frame: CANVAS, args: {}},
      {v: 1, verb: "failed", frame: CANVAS, args: {stage: "runtime"}}
    ]

    try {
      activation("inactive")
      for (const standing of ["live", "hidden", "disconnected"]) {
        for (const message of reports) {
          stand(bridge.el, standing)
          const before = forwarded(bridge.events).length
          await send(bridge, port, message)
          assert.equal(
            forwarded(bridge.events).length - before,
            standing === "disconnected" ? 0 : 1,
            `${message.verb}, ${standing}`
          )
        }
      }
      assert.deepEqual(forwarded(bridge.events), [...reports, ...reports])
      assert.equal(bridge.hook.dropped, reports.length)
    } finally {
      bridge.close()
      port.close()
    }
  })

  // A canvas page's SDK behind the bridge, the page reporting while the
  // canvas is hidden: its report reaches the view then, not lost until
  // the canvas is shown again.
  for (const verb of ["ready", "failed"]) {
    test(`a hidden canvas page's ${verb} reaches the view while it is hidden`, async () => {
      const bridge = connect()
      const win = frameWindow()
      const {api, onWindowMessage, onPageError} = createClient({win, fetchFn: fetch, base: "http://127.0.0.1/"})
      const states = []
      api.on("state", (state) => states.push(state))

      bridge.el.contentWindow = {
        postMessage: (data, _origin, transfer) => onWindowMessage({source: win.parent, data, ports: transfer})
      }
      const {handlers} = mountCanvas(canvasElement({frames: [bridge.el]}))
      bridge.el.dispatchEvent(new Event("load"))
      const reported = () => forwarded(bridge.events).filter((message) => message.verb === verb)

      try {
        await eventually(() => states.length === 1)

        handlers.frame_state({frame: CANVAS, state: "frozen"})
        bridge.el.wrapper.dataset.canvasShown = "false"
        await eventually(() => states.length === 2)

        if (verb === "failed") onPageError({type: "error", message: "Uncaught Error: drawing failed"})
        else api.ready()
        await eventually(() => reported().length === 1)

        assert.deepEqual(states, ["live", "frozen"])
        assert.deepEqual(reported(), [{v: 1, verb, frame: CANVAS, args: verb === "failed" ? {stage: "load"} : {}}])
        assert.equal(bridge.hook.dropped, 0)
      } finally {
        bridge.close()
        bridge.hook._port?.close()
      }
    })
  }

  test("a validation frame's open, ask and settings are dropped, pressed or not; its ready and failed reach the view", async () => {
    const bridge = connect({reply: VALIDATION})
    const port = bridge.load()
    const asks = [
      {v: 1, verb: "open", frame: CANVAS, args: OPEN},
      {v: 1, verb: "ask", frame: CANVAS, args: ASK},
      {v: 1, verb: "settings", frame: CANVAS, args: SETTINGS}
    ]
    const passes = [
      {v: 1, verb: "ready", frame: CANVAS, args: {}},
      {v: 1, verb: "failed", frame: CANVAS, args: {stage: "load"}}
    ]

    try {
      activation("active")
      focus(bridge.el)
      for (const message of [...asks, ...passes]) await send(bridge, port, message)
      assert.deepEqual(forwarded(bridge.events), passes)
      assert.equal(bridge.hook.dropped, asks.length)
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("a canvas's request, grant and press reach no view and are answered nothing, whatever the person's input", async () => {
    const bridge = connect()
    const port = bridge.load()
    bridge.hook.lifespan = 0
    const [request] = fixture.shell.filter(({verb}) => verb === "request").map(({message}) => ({...message, frame: CANVAS}))
    const asks = [
      request,
      {v: 1, verb: "grant", frame: CANVAS, args: {ref: "r:local.openai"}},
      {v: 1, verb: "press", frame: CANVAS, args: {control: "pause-digest", call: 1}}
    ]

    try {
      await eventually(() => bridge.heard.length === 3)
      for (const state of ["inactive", "active"]) {
        activation(state)
        focus(bridge.el)
        for (const message of asks) await send(bridge, port, message)
      }
      await new Promise((resolve) => setTimeout(resolve, 20)) // sleep-ok: room for a stray answer to arrive
      assert.deepEqual(forwarded(bridge.events), [])
      assert.equal(bridge.hook.dropped, 2 * asks.length)
      assert.deepEqual(bridge.heard.slice(3), [])

      // The positive control: on the same input, the canvas's open reaches the view.
      await send(bridge, port, {v: 1, verb: "open", frame: CANVAS, args: OPEN})
      assert.deepEqual(forwarded(bridge.events), [{v: 1, verb: "open", frame: CANVAS, args: OPEN}])
    } finally {
      bridge.close()
      port.close()
    }
  })

  test("a hidden canvas's page hears it frozen, acts on nothing, and shown again hears it live once", async () => {
    const bridge = connect()
    const win = frameWindow()
    const {api, onWindowMessage} = createClient({win, fetchFn: fetch, base: "http://127.0.0.1/"})
    const states = []
    api.on("state", (state) => states.push(state))

    bridge.el.contentWindow = {
      postMessage: (data, _origin, transfer) => onWindowMessage({source: win.parent, data, ports: transfer})
    }
    const {handlers} = mountCanvas(canvasElement({frames: [bridge.el]}))
    bridge.el.dispatchEvent(new Event("load"))
    bridge.hook.lifespan = 0
    const pressed = () => {
      input(bridge.el)
      api.ask(ASK.widget)
    }

    try {
      await eventually(() => states.length === 1)

      handlers.frame_state({frame: CANVAS, state: "frozen"})
      bridge.el.wrapper.dataset.canvasShown = "false"
      await eventually(() => states.length === 2)
      pressed()
      await eventually(() => bridge.hook.dropped === 1)

      handlers.frame_state({frame: CANVAS, state: "live"})
      bridge.el.wrapper.dataset.canvasShown = "true"
      await eventually(() => states.length === 3)
      pressed()
      await eventually(() => forwarded(bridge.events).length === 1)
      await new Promise((resolve) => setTimeout(resolve, 20))

      assert.deepEqual(states, ["live", "frozen", "live"])
      assert.deepEqual(forwarded(bridge.events), [{v: 1, verb: "ask", frame: CANVAS, args: ASK}])
      assert.equal(bridge.hook.dropped, 1)
    } finally {
      bridge.close()
      bridge.hook._port?.close()
    }
  })

  test("a second load closes its port and reports the frame gone", async () => {
    const bridge = connect()
    const port = bridge.load()
    await eventually(() => bridge.heard.length === 3)

    bridge.el.dispatchEvent(new Event("load"))
    assert.deepEqual(bridge.events.at(-1), {event: "frame_gone", payload: {frame: CANVAS}})
    assert.equal(bridge.hook._port, null)
    assert.equal(bridge.posted.length, 1)
    bridge.close()
    port.close()
  })
})

describe("a request, from an app's frame", () => {
  const APP = {credential: "frm.v1.app"}
  const KINDS = [{kind: "app", frame: FRAME, reply: APP, app: true, opened: 1}]
  const [ASK] = fixture.shell.filter(({verb}) => verb === "request").map(({message}) => message.args)
  const request = (frame, call) => ({v: 1, verb: "request", frame, args: {...ASK, call}})
  const cancelled = (frame, call, reason = null) => ({
    v: 1,
    verb: "decided",
    frame,
    args: {call, outcome: "cancelled", ...(reason === null ? {} : {reason})}
  })
  // The answers to a request the frame heard over its port.
  const answers = (bridge) => bridge.heard.filter(({verb}) => verb === "requested" || verb === "decided")
  const inputs = (events) => events.filter(({event}) => event === "frame_verb").map(({payload}) => payload.input)
  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

  beforeEach(shellDocument)

  for (const {kind, frame, reply, app, opened} of KINDS) {
    test(`a ${kind}'s reaches the view only under the shell's activation with the frame focused, live, shown and not inert; one dropped is told it did not run`, async () => {
      const bridge = connectBridge({reply, frame, app})
      const port = bridge.load()
      bridge.hook.lifespan = 0
      let call = 0
      const ask = async () => {
        const message = request(frame, ++call)
        await send(bridge, port, message)
        return message
      }

      try {
        await eventually(() => bridge.heard.length === opened)
        activation("inactive")
        focus(bridge.el)
        await ask()
        activation("active")
        focus({id: "another element"})
        await ask()
        focus(bridge.el)
        stand(bridge.el, "hidden")
        await ask()
        stand(bridge.el, "disconnected")
        await ask()
        stand(bridge.el, "live")
        bridge.el.wrapper.inert = true
        await ask()
        bridge.el.wrapper.inert = false
        assert.deepEqual(forwarded(bridge.events), [])

        // The positive control: an input of the person's in the frame.
        const passed = await ask()
        assert.deepEqual(forwarded(bridge.events), [passed])
        assert.deepEqual(inputs(bridge.events), [1])
        await eventually(() => answers(bridge).length === 5)
        await sleep(20)
        assert.deepEqual(answers(bridge), [1, 2, 3, 4, 5].map((dropped) => cancelled(frame, dropped)))
      } finally {
        bridge.close()
      }
    })

    test(`a ${kind}'s within the lifespan of the last spend is dropped too_soon, and one under a call used already is dropped unanswered`, async () => {
      const bridge = connectBridge({reply, frame, app})
      const port = bridge.load()
      bridge.hook.lifespan = 200

      try {
        await eventually(() => bridge.heard.length === opened)
        input(bridge.el)
        await send(bridge, port, request(frame, 1))
        await send(bridge, port, request(frame, 2))
        await send(bridge, port, request(frame, 2))
        await send(bridge, port, request(frame, 1))
        assert.equal(bridge.hook.dropped, 3)

        // A press in the shell's chrome spends the activation too.
        await sleep(220)
        input(bridge.el)
        chromePress()
        await send(bridge, port, request(frame, 3))

        await sleep(220)
        input(bridge.el)
        await send(bridge, port, request(frame, 4))
        assert.deepEqual(forwarded(bridge.events), [request(frame, 1), request(frame, 4)])
        assert.deepEqual(inputs(bridge.events), [1, 2])
        await eventually(() => answers(bridge).length === 2)
        await sleep(20)
        assert.deepEqual(answers(bridge), [cancelled(frame, 2, "too_soon"), cancelled(frame, 3, "too_soon")])
      } finally {
        bridge.close()
      }
    })
  }

  test("an app's other verbs reach the view while it acts, with no input of the person's, and none while it is frozen", async () => {
    const bridge = connectBridge({reply: APP, frame: FRAME, app: true})
    const port = bridge.load()
    const verbs = [
      {v: 1, verb: "ready", frame: FRAME, args: {}},
      {v: 1, verb: "title", frame: FRAME, args: {title: "Lisbon"}},
      {v: 1, verb: "open", frame: FRAME, args: {ref: "t:local.weather", call: 1}}
    ]

    try {
      activation("inactive")
      for (const message of verbs) await send(bridge, port, message)
      assert.deepEqual(forwarded(bridge.events), verbs)
      assert.deepEqual(inputs(bridge.events), [undefined, undefined, undefined])

      // Frozen, it reaches nothing; an open is told it did not run.
      bridge.el.dispatchEvent(stateEvent("frozen"))
      await send(bridge, port, verbs[0])
      await send(bridge, port, {v: 1, verb: "open", frame: FRAME, args: {ref: "t:local.weather", call: 2}})
      assert.equal(forwarded(bridge.events).length, verbs.length)
      assert.equal(bridge.hook.dropped, 2)
      await eventually(() => bridge.heard.some(({verb}) => verb === "opened"))
      assert.deepEqual(
        bridge.heard.filter(({verb}) => verb === "opened"),
        [{v: 1, verb: "opened", frame: FRAME, args: {call: 2, outcome: "cancelled"}}]
      )
    } finally {
      bridge.close()
    }
  })

  test("an app's credential reaches the view only on an input of the person's in the frame, carrying its ordinal; one dropped is told its prompt closed unsaved", async () => {
    const bridge = connectBridge({reply: APP, frame: FRAME, app: true})
    const port = bridge.load()
    bridge.hook.lifespan = 0
    const credential = {v: 1, verb: "credential", frame: FRAME, args: {name: "weather-api"}}

    try {
      await eventually(() => bridge.heard.length === 1)
      activation("inactive")
      focus(bridge.el)
      await send(bridge, port, credential)
      activation("active")
      focus({id: "another element"})
      await send(bridge, port, credential)
      assert.deepEqual(forwarded(bridge.events), [])
      assert.equal(bridge.hook.dropped, 2)
      const closed = {v: 1, type: "cyfr:credential-closed", frame: FRAME, saved: false}
      await eventually(() => bridge.heard.length === 3)

      // The positive control: an input of the person's in the frame.
      input(bridge.el)
      await send(bridge, port, credential)
      assert.deepEqual(forwarded(bridge.events), [credential])
      assert.deepEqual(inputs(bridge.events), [1])
      await new Promise((resolve) => setTimeout(resolve, 20))
      assert.deepEqual(bridge.heard.slice(1), [closed, closed])
    } finally {
      bridge.close()
    }
  })

  test("an app's open under a call number it used already is dropped and answered nothing, whatever its input", async () => {
    const bridge = connectBridge({reply: APP, frame: FRAME, app: true})
    const port = bridge.load()
    const open = {v: 1, verb: "open", frame: FRAME, args: {ref: "t:local.weather", call: 1}}

    try {
      activation("inactive")
      await send(bridge, port, open)
      await send(bridge, port, open)
      await send(bridge, port, {...open, args: {...open.args, call: 0}})
      assert.deepEqual(forwarded(bridge.events), [open])
      assert.equal(bridge.hook.dropped, 2)
      await sleep(20)
      assert.deepEqual(
        bridge.heard.filter(({verb}) => verb === "opened"),
        []
      )

      // The next call number goes on.
      const next = {...open, args: {...open.args, call: 2}}
      await send(bridge, port, next)
      assert.deepEqual(forwarded(bridge.events), [open, next])
    } finally {
      bridge.close()
    }
  })

  test("the shell's requested and decided reach an app's frame once its port is open, and nothing else of a canvas's", async () => {
    const bridge = connectBridge({reply: APP, frame: FRAME, app: true})
    const tell = (verb, args) => bridge.el.dispatchEvent(new CustomEvent(TO_CANVAS_EVENT, {detail: {verb, args}}))
    const rows = fixture.canvas.to_frame.valid
      .map(({message}) => message)
      .filter(({verb, frame}) => frame === FRAME && (verb === "requested" || verb === "decided"))
    assert.deepEqual(
      rows.map(({verb}) => verb),
      ["requested", "decided"]
    )

    // Before the handshake: posted nowhere, held for nothing.
    tell(rows[0].verb, rows[0].args)
    bridge.load()

    try {
      await eventually(() => bridge.heard.length === 1)
      for (const {verb, args} of rows) tell(verb, args)
      tell("card", {call: 3, outcome: "accepted"})
      tell("prefs", {call: 3, outcome: "saved", document: {}, revision: 1})
      tell("posture", {posture: "desk"})
      tell("decided", {call: 3, outcome: "approved", reason: "declined"})
      bridge.el.dispatchEvent(stateEvent("frozen"))

      await eventually(() => bridge.heard.length === 3)
      await sleep(20)
      assert.deepEqual(bridge.heard.slice(1), rows)
    } finally {
      bridge.close()
    }
  })

  test("an app's page asks through the SDK: dropped, it settles cancelled; forwarded, the shell's answers settle it", async () => {
    const el = canvasFrame(FRAME)
    delete el.dataset.frameKind
    const win = frameWindow()
    const {api, onWindowMessage} = createClient({win, fetchFn: fetch, base: "http://127.0.0.1/"})
    let port = null
    el.contentWindow = {
      postMessage: (data, _origin, transfer) => {
        port = transfer[0]
        onWindowMessage({source: win.parent, data, ports: transfer})
      }
    }
    const {hook, events} = mountBridge(el, APP)
    hook.lifespan = 0
    const tell = (verb, args) => el.dispatchEvent(new CustomEvent(TO_CANVAS_EVENT, {detail: {verb, args}}))

    try {
      el.dispatchEvent(new Event("load"))
      await eventually(() => api.frame === FRAME)

      activation("inactive")
      const dropped = api.request(ASK.operation, ASK.args)
      assert.deepEqual({...(await dropped)}, {outcome: "cancelled"})
      assert.equal(await dropped.requested, null)

      input(el)
      const asking = api.request(ASK.operation, ASK.args)
      await eventually(() => forwarded(events).length === 1)
      const [message] = forwarded(events)
      assert.deepEqual(message, request(FRAME, 2))

      tell("requested", {call: 2, request: "req_9fKd02LmQpZx7Yt1Rw5sVa"})
      assert.equal(await asking.requested, "req_9fKd02LmQpZx7Yt1Rw5sVa")
      tell("decided", {call: 2, outcome: "approved"})
      assert.deepEqual({...(await asking)}, {outcome: "approved"})
    } finally {
      hook.destroyed()
      port?.close()
    }
  })
})

describe("an app opened again on another subject", () => {
  test("its bridge posts the new subject over its port once it runs, and the SDK hears it", async () => {
    const el = frameElement(FRAME)
    const win = frameWindow()
    const {api, onWindowMessage} = createClient({win, fetchFn: fetch, base: "http://127.0.0.1/"})
    el.contentWindow = {
      postMessage: (data, _origin, transfer) => onWindowMessage({source: win.parent, data, ports: transfer})
    }
    const first = {kind: "run", id: "exec_first"}
    const second = {kind: "run", id: "exec_second"}
    const {hook} = mountBridge(el, {credential: "frm.v1.app", subject: first})
    const {handlers} = mountCanvas(canvasElement({frames: [el]}))
    const heard = []
    api.on("subject", (subject) => heard.push({...subject}))

    try {
      el.dispatchEvent(new Event("load"))
      await eventually(() => api.subject !== null && api.frame === FRAME)
      assert.deepEqual({...api.subject}, first)

      handlers.frame_subject({frame: FRAME, subject: second})
      await eventually(() => heard.length > 0 && heard.at(-1).id === "exec_second")
      assert.deepEqual({...api.subject}, second)
    } finally {
      hook.destroyed()
      hook._port?.close()
    }
  })
})

describe("a closed credential prompt", () => {
  test("reaches only the frame it names, whose bridge tells the frame whether it was saved", async () => {
    const frame = frameElement(FRAME)
    const other = frameElement(OTHER)
    const {hook: bridge} = mountBridge(frame)
    const channel = new MessageChannel()
    bridge._port = channel.port1
    const heard = []
    channel.port2.onmessage = (event) => heard.push(event.data)
    const elsewhere = []
    other.addEventListener(CREDENTIAL_CLOSED_EVENT, (event) => elsewhere.push(event.detail))

    // The ports are closed however the test ends: an open port keeps the
    // runner's process alive.
    try {
      const {handlers} = mountCanvas(canvasElement({frames: [frame, other]}))
      handlers.frame_credential({frame: FRAME, saved: true})
      handlers.frame_credential({frame: FRAME, saved: "yes"})
      handlers.frame_credential({frame: "short", saved: false})
      handlers.frame_credential(null)

      await new Promise((resolve) => setTimeout(resolve, 20))
      assert.deepEqual(heard, [{v: 1, type: "cyfr:credential-closed", frame: FRAME, saved: true}])
      assert.deepEqual(elsewhere, [])
    } finally {
      bridge.destroyed()
      channel.port2.close()
    }
  })
})

describe("a rotated credential", () => {
  // Wait for a condition, in bounded steps.
  async function eventually(check) {
    for (let i = 0; i < 100 && !check(); i++) await new Promise((resolve) => setTimeout(resolve, 5))
    assert.ok(check(), "the condition never held")
  }

  const RENEWED = "frm.v2.cmVuZXdlZC1mcmFtZS1jcmVkZW50aWFs"

  // A frame whose bridge has taken its handshake: its port's far end, and
  // every message it hears.
  function handshaken(id, dataset = {}, reply = {credential: "frm.v2.first"}) {
    const el = frameElement(id, "live", dataset)
    const transfers = []
    el.contentWindow = {postMessage: (_data, _origin, transfer) => transfers.push(...(transfer || []))}
    const {hook} = mountBridge(el, reply)
    el.dispatchEvent(new Event("load"))
    const heard = []
    const port = transfers[0]
    if (port) port.onmessage = (event) => heard.push(event.data)
    return {el, hook, port, heard}
  }

  test("reaches only the frame it names: frame A's never reaches frame B's port", async () => {
    const a = handshaken(FRAME)
    const b = handshaken(OTHER)

    try {
      await eventually(() => a.heard.length === 1 && b.heard.length === 1)
      const {handlers} = mountCanvas(canvasElement({frames: [a.el, b.el]}))

      handlers.frame_bearer({frame: FRAME, credential: RENEWED})
      handlers.frame_bearer({frame: FRAME, credential: ""})
      handlers.frame_bearer({frame: "short", credential: RENEWED})
      handlers.frame_bearer({frame: FRAME})
      handlers.frame_bearer(null)

      await eventually(() => a.heard.length === 2)
      await new Promise((resolve) => setTimeout(resolve, 20))
      assert.deepEqual(a.heard.slice(1), [{v: 1, type: "cyfr:credential", frame: FRAME, credential: RENEWED}])
      assert.equal(b.heard.length, 1)
      assert.ok(!JSON.stringify(b.heard).includes(RENEWED))
    } finally {
      for (const {hook, port} of [a, b]) {
        hook.destroyed()
        port?.close()
      }
    }
  })

  test("a canvas's frame is handed one as every frame is", async () => {
    const [{frame, reply}] = fixture.canvas.handshake.valid
    const canvas = handshaken(frame, {frameKind: "canvas"}, reply)

    try {
      await eventually(() => canvas.heard.some((message) => message.type === CREDENTIAL))
      const {handlers} = mountCanvas(canvasElement({frames: [canvas.el]}))
      handlers.frame_bearer({frame, credential: RENEWED})
      handlers.frame_bearer({frame, credential: ""})

      await eventually(() => canvas.heard.filter((message) => message.type === CREDENTIAL).length === 2)
      await new Promise((resolve) => setTimeout(resolve, 20))
      assert.deepEqual(
        canvas.heard.filter((message) => message.type === CREDENTIAL),
        [
          {v: 1, type: CREDENTIAL, frame, credential: reply.credential},
          {v: 1, type: CREDENTIAL, frame, credential: RENEWED}
        ]
      )
    } finally {
      canvas.hook.destroyed()
      canvas.port?.close()
    }
  })
})

describe("Ctrl+Alt+S", () => {
  test("on the shell's page asks the shell for nothing and is left to the page", () => {
    const pushed = []
    const hook = Object.assign(Object.create(Canvas), {
      el: canvasElement().hook,
      pushEventTo: () => {},
      pushEvent: (event, payload) => pushed.push({event, payload}),
      handleEvent: () => {}
    })
    hook.mounted()

    const press = (keys) => {
      let prevented = false
      listeners.keydown({...keys, preventDefault: () => (prevented = true)})
      return prevented
    }

    assert.equal(press({key: "s", code: "KeyS", ctrlKey: true, altKey: true}), false)
    assert.equal(press({key: "S", code: "KeyS", ctrlKey: true, altKey: true}), false)
    assert.deepEqual(pushed, [])

    hook.destroyed()
    assert.equal(listeners.keydown, undefined)
  })
})

describe("the signal grammar", () => {
  test("a frame_credential payload is a frame id and a boolean, and nothing else", () => {
    assert.deepEqual(credentialSignal({frame: FRAME, saved: false}), {frame: FRAME, saved: false})
    assert.equal(credentialSignal({frame: FRAME, saved: 1}), null)
    assert.equal(credentialSignal({frame: FRAME}), null)
    assert.equal(credentialSignal("saved"), null)
  })

  test("a frame_bearer payload is a frame id and a non-empty credential, and nothing else", () => {
    assert.deepEqual(bearerSignal({frame: FRAME, credential: "x"}), {frame: FRAME, credential: "x"})
    assert.equal(bearerSignal({frame: FRAME, credential: ""}), null)
    assert.equal(bearerSignal({frame: FRAME, credential: 1}), null)
    assert.equal(bearerSignal({frame: "x", credential: "y"}), null)
    assert.equal(bearerSignal(null), null)
  })

  test("a frame_state payload is a frame id and live or frozen, and nothing else", () => {
    assert.deepEqual(frameSignal({frame: FRAME, state: "live"}), {frame: FRAME, state: "live"})
    assert.equal(frameSignal({frame: FRAME, state: "disconnected"}), null)
    assert.equal(frameSignal({frame: "x", state: "live"}), null)
    assert.equal(frameSignal("frozen"), null)
  })

  test("a canvas_installed payload is a frame id and a list, and nothing else", () => {
    assert.deepEqual(installedSignal({frame: FRAME, tinctures: []}), {frame: FRAME, tinctures: []})
    assert.equal(installedSignal({frame: FRAME, tinctures: {}}), null)
    assert.equal(installedSignal({frame: "x", tinctures: []}), null)
    assert.equal(installedSignal(null), null)
  })

  test("a frame acts only live with the socket up", () => {
    let standing = {state: "live", connected: true}
    assert.equal(acting(standing), true)
    standing = nextStanding(standing, "disconnected")
    assert.equal(acting(standing), false)
    standing = nextStanding(standing, "frozen")
    standing = nextStanding(standing, "reconnected")
    assert.equal(acting(standing), false)
    standing = nextStanding(standing, "live")
    assert.equal(acting(standing), true)
    assert.deepEqual(nextStanding(standing, "bogus"), standing)
  })
})
