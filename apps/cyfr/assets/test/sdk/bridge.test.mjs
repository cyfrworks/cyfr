// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, describe, test} from "node:test"

import IframeBridge from "../../js/hooks/iframe_bridge.js"
import {createClient} from "../../js/sdk/client.js"
import {FRAME_BEARER_EVENT, FRAME_KEY_EVENT, FRAME_STATE_EVENT} from "../../js/canvas/signals.js"
import {CREDENTIAL, HANDSHAKE, toFrameMessage} from "../../js/sdk/wire.js"
import {credentialOf, eventually, fixture, frameWindow} from "./support.mjs"

const FRAME = "frm_01a09fee2e4f"
const CREDENTIAL_VALUE = credentialOf(fixture.requests[0].headers.authorization)

const hooks = []
afterEach(() => {
  for (const hook of hooks.splice(0)) hook.destroyed()
})

// The hook mounted on an app's frame element drawn in its shown wrapper,
// with the view played by `pushEvent`: the handshake is answered with
// `reply`, and every event is recorded. What the shell posts to the frame's
// window is recorded in `posted`.
function mountBridge({reply = {credential: CREDENTIAL_VALUE}} = {}) {
  const posted = []
  const events = []
  const el = new EventTarget()
  el.dataset = {frameId: FRAME}
  const wrapper = {dataset: {canvasShown: "true"}}
  el.closest = (selector) => (selector === "[data-canvas-shown]" ? wrapper : null)
  el.contentWindow = {postMessage: (data, origin, transfer) => posted.push({data, origin, transfer})}

  const hook = Object.assign(Object.create(IframeBridge), {
    el,
    pushEvent(event, payload, onReply) {
      events.push({event, payload})
      if (event === "frame_handshake" && onReply) onReply(reply)
    }
  })

  hook.mounted()
  hooks.push(hook)
  return {hook, el, posted, events, load: () => el.dispatchEvent(new Event("load"))}
}

// The frame's end of the handshake: its port and the first message on it.
async function frameEnd(posted) {
  const [{transfer}] = posted
  const port = transfer[0]
  const first = new Promise((resolve) => {
    port.onmessage = (event) => resolve(event.data)
  })
  return {port, first: await first}
}

describe("the handshake", () => {
  test("the first load posts a port and the frame id; the credential goes over the port", async () => {
    const {posted, events, load} = mountBridge()
    load()

    assert.deepEqual(events, [{event: "frame_handshake", payload: {frame: FRAME}}])
    assert.equal(posted.length, 1)

    const [{data, origin, transfer}] = posted
    assert.deepEqual(data, {v: 1, type: HANDSHAKE, frame: FRAME})
    assert.equal(origin, "*")
    assert.equal(transfer.length, 1)
    assert.ok(!JSON.stringify(data).includes(CREDENTIAL_VALUE))

    const {port, first} = await frameEnd(posted)
    assert.deepEqual(first, {v: 1, type: CREDENTIAL, frame: FRAME, credential: CREDENTIAL_VALUE})
    port.close()
  })

  test("a view that answers no credential gets no handshake", () => {
    const {posted, load} = mountBridge({reply: {error: "no_credential"}})
    load()
    assert.equal(posted.length, 0)
  })

  test("a later load gets no second handshake, and the port is closed", async () => {
    const {hook, posted, events, load} = mountBridge()
    load()
    const {port} = await frameEnd(posted)

    load()
    assert.equal(events.length, 1)
    assert.equal(posted.length, 1)
    assert.equal(hook._port, null)

    // A verb on the closed port reaches nothing.
    port.postMessage(fixture.shell[3].message)
    await new Promise((resolve) => setTimeout(resolve, 20))
    assert.equal(events.length, 1)
    port.close()
  })

  test("the bridge listens to no window message and to no input of the shell page's", () => {
    const added = []
    const previous = globalThis.window
    globalThis.window = {addEventListener: (type) => added.push(type)}

    try {
      mountBridge().load()
      assert.deepEqual(added, [])
    } finally {
      if (previous === undefined) delete globalThis.window
      else globalThis.window = previous
    }
  })
})

describe("what the port carries", () => {
  async function connected() {
    const bridge = mountBridge()
    bridge.load()
    const {port} = await frameEnd(bridge.posted)
    return {...bridge, port}
  }

  // A send of acts on cards is a canvas's alone (below), and a key goes
  // to the page's chord; every other verb of an app's, its request and
  // credential among them, needs no input of the person's.
  test("each shell verb but a key and a send of acts reaches the view as frame_verb for this shown frame, with no input", async () => {
    const {port, events} = await connected()
    // A frame numbers its calls upward, one count for all.
    let call = 0
    const messages = fixture.shell
      .filter(({verb}) => !["key", "card"].includes(verb))
      .map(({message}) => ("call" in message.args ? {...message, args: {...message.args, call: ++call}} : message))
    assert.ok(messages.some(({verb}) => verb === "request") && messages.some(({verb}) => verb === "credential"))

    for (const message of messages) port.postMessage(message)

    await eventually(() => events.length === 1 + messages.length)
    assert.deepEqual(
      events.slice(1),
      messages.map((message) => ({event: "frame_verb", payload: {frame: FRAME, message}}))
    )
    port.close()
  })

  test("a verb carrying data, another frame's verb and a data request are dropped and counted", async () => {
    const {hook, el, port, events} = await connected()

    port.postMessage({v: 1, verb: "ready", frame: FRAME, args: {payload: {input: 1}}})
    port.postMessage({v: 1, verb: "ready", frame: "frm_another_frame", args: {}})
    port.postMessage({type: "cyfr:request", action: "invoke", id: "req_1", payload: {}})
    port.postMessage({v: 1, verb: "invoke", frame: FRAME, args: {}})

    await eventually(() => hook.dropped === 4)
    assert.equal(el.dataset.dropped, "4")
    assert.equal(events.length, 1)
    port.close()
  })

  test("the count outlives a patch of the frame's element, which takes the view's attributes", async () => {
    const {hook, el, port} = await connected()

    port.postMessage({v: 1, verb: "invoke", frame: FRAME, args: {}})
    await eventually(() => hook.dropped === 1)

    // The view's render carries no data-dropped: a patch of the element
    // removes it, and then the hook is told the element was updated.
    delete el.dataset.dropped
    hook.updated()
    assert.equal(el.dataset.dropped, "1")
    port.close()
  })
})

describe("a rotated credential", () => {
  const RENEWED = "frm.v2.cmVuZXdlZC1mcmFtZS1jcmVkZW50aWFs"
  const rotate = (el, credential = RENEWED) =>
    el.dispatchEvent(new CustomEvent(FRAME_BEARER_EVENT, {detail: {credential}}))

  // Every message the frame's end of the port receives.
  function heardOn(port) {
    const heard = []
    port.onmessage = (event) => heard.push(event.data)
    return heard
  }

  test("goes over the port, as the handshake's credential message, and nowhere else", async () => {
    const {el, posted, load} = mountBridge()
    load()
    const {port} = await frameEnd(posted)
    const heard = heardOn(port)

    rotate(el)
    rotate(el, "")
    rotate(el, 42)

    await eventually(() => heard.length === 1)
    await new Promise((resolve) => setTimeout(resolve, 20))
    assert.deepEqual(heard, [{v: 1, type: CREDENTIAL, frame: FRAME, credential: RENEWED}])
    assert.equal(posted.length, 1)
    port.close()
  })

  test("one before the handshake, or after a later load, goes nowhere", async () => {
    const {el, posted, load} = mountBridge()
    rotate(el)
    assert.equal(posted.length, 0)

    load()
    const {port} = await frameEnd(posted)
    const heard = heardOn(port)
    load()
    rotate(el)

    await new Promise((resolve) => setTimeout(resolve, 20))
    assert.deepEqual(heard, [])
    assert.equal(posted.length, 1)
    port.close()
  })
})

describe("the SDK and the bridge together", () => {
  test("a frame's ready() reaches the view through the port the bridge handed it", async () => {
    const {posted, events, load} = mountBridge()
    const win = frameWindow()
    const {api, onWindowMessage} = createClient({win, fetchFn: fetch, base: "http://127.0.0.1/"})

    load()
    const [{data, transfer}] = posted
    onWindowMessage({source: win.parent, data, ports: transfer})
    await eventually(() => api.frame === FRAME)

    api.ready()
    await eventually(() => events.length === 2)
    assert.deepEqual(events[1], {
      event: "frame_verb",
      payload: {frame: FRAME, message: {v: 1, verb: "ready", frame: FRAME, args: {}}}
    })
    transfer[0].close()
  })
})

// ---- a canvas's send of acts on cards ----------------------------------------------

describe("a canvas's send of acts on cards", () => {
  const LIVE = fixture.canvas.handshake.valid.find(({reply}) => reply.canvas.mode === "live")
  const VALIDATION = fixture.canvas.handshake.valid.find(({reply}) => reply.canvas.mode === "validation")
  const CANVAS = LIVE.frame
  const shellArgs = (verb) => fixture.shell.find((vector) => vector.verb === verb).message.args
  const ACTS = shellArgs("card").acts

  // A frame drawn in its shown wrapper, a canvas's unless `app`, whose
  // bridge is answered `reply` for its handshake: once loaded, its end of
  // the port and every message heard there.
  async function frameOf({reply = LIVE.reply, app = false} = {}) {
    const el = new EventTarget()
    el.dataset = {frameId: CANVAS, frameState: "live", ...(app ? {} : {frameKind: "canvas"})}
    el.wrapper = {dataset: {canvasShown: "true"}, inert: false}
    el.closest = (selector) => {
      if (selector === "[data-canvas-shown]") return el.wrapper
      if (selector === "[inert]") return el.inert ? el : el.wrapper.inert ? el.wrapper : null
      return null
    }
    const posted = []
    el.contentWindow = {postMessage: (data, origin, transfer) => posted.push({data, origin, transfer})}
    const events = []
    const hook = Object.assign(Object.create(IframeBridge), {
      el,
      pushEvent(event, payload, onReply) {
        events.push({event, payload})
        if (event === "frame_handshake" && onReply) onReply(reply)
      }
    })
    hook.mounted()
    hooks.push(hook)
    el.dispatchEvent(new Event("load"))
    const port = posted[0].transfer[0]
    const heard = []
    port.onmessage = (event) => heard.push(event.data)
    cleanups.push(() => port.close())
    // The handshake's own messages, read before the test speaks.
    await eventually(() => heard.length === (app ? 1 : 3))
    heard.splice(0)
    return {el, hook, events, port, heard}
  }

  const cleanups = []
  afterEach(() => {
    for (const cleanup of cleanups.splice(0)) cleanup()
  })

  // Post `message` and wait until the bridge forwarded or dropped it.
  async function send(frame, verb, args) {
    const before = frame.hook.dropped + frame.events.length
    frame.port.postMessage({v: 1, verb, frame: CANVAS, args})
    await eventually(() => frame.hook.dropped + frame.events.length > before)
  }
  const forwarded = ({events}) => events.filter(({event}) => event === "frame_verb").map(({payload}) => payload)
  const card = (call) => ({acts: ACTS, call})
  const settle = () => new Promise((resolve) => setTimeout(resolve, 20))

  test("a card is forwarded from the shown, live canvas, twice within a second", async () => {
    const frame = await frameOf()

    await send(frame, "card", card(1))
    await send(frame, "card", card(2))
    assert.deepEqual(forwarded(frame), [
      {frame: CANVAS, message: {v: 1, verb: "card", frame: CANVAS, args: card(1)}},
      {frame: CANVAS, message: {v: 1, verb: "card", frame: CANVAS, args: card(2)}}
    ])
    assert.equal(frame.hook.dropped, 0)
  })

  test("a card and the canvas's other verbs go one after another, none waiting on another or on an input", async () => {
    const frame = await frameOf()
    const open = (call) => ({ref: "t:local.vault", call})

    await send(frame, "open", open(1))
    await send(frame, "card", card(2))
    await send(frame, "open", open(3))
    await send(frame, "card", card(4))
    await send(frame, "open", open(5))

    assert.deepEqual(
      forwarded(frame).map(({message, ...rest}) => [message.verb, message.args.call, rest]),
      [
        ["open", 1, {frame: CANVAS}],
        ["card", 2, {frame: CANVAS}],
        ["open", 3, {frame: CANVAS}],
        ["card", 4, {frame: CANVAS}],
        ["open", 5, {frame: CANVAS}]
      ]
    )
    assert.equal(frame.hook.dropped, 0)
    assert.deepEqual(frame.heard, [])
  })

  test("a card whose call number was used already is dropped and answered nothing", async () => {
    const frame = await frameOf()
    await send(frame, "card", card(5))
    await send(frame, "card", card(5))
    await send(frame, "card", card(3))
    // One count for every call: an open under a send's number is dropped too.
    await send(frame, "open", {ref: "t:local.vault", call: 4})
    await settle()

    assert.equal(forwarded(frame).length, 1)
    assert.equal(frame.hook.dropped, 3)
    assert.deepEqual(frame.heard, [])
  })

  test("a card the bridge drops is answered at once, cancelled, naming no reason: hidden, frozen or with the socket down", async () => {
    const standings = {
      hidden: (el) => (el.wrapper.dataset.canvasShown = "false"),
      inert: (el) => (el.wrapper.inert = true),
      frozen: (el) => el.dispatchEvent(new CustomEvent(FRAME_STATE_EVENT, {detail: {state: "frozen"}})),
      disconnected: (el) => el.dispatchEvent(new CustomEvent(FRAME_STATE_EVENT, {detail: {state: "disconnected"}}))
    }
    for (const [standing, put] of Object.entries(standings)) {
      const frame = await frameOf()
      put(frame.el)
      await settle()
      frame.heard.splice(0)
      await send(frame, "card", card(7))
      await eventually(() => frame.heard.length === 1)

      assert.deepEqual(forwarded(frame), [], standing)
      assert.deepEqual(frame.heard, [{v: 1, verb: "card", frame: CANVAS, args: {call: 7, outcome: "cancelled"}}], standing)
    }
  })

  test("the SDK behind the bridge settles a dropped card cancelled at once, without its wait", async () => {
    const el = new EventTarget()
    el.dataset = {frameId: CANVAS, frameState: "live", frameKind: "canvas"}
    el.wrapper = {dataset: {canvasShown: "false"}, inert: false}
    el.closest = (selector) => (selector === "[data-canvas-shown]" ? el.wrapper : null)
    const win = frameWindow()
    const {api, onWindowMessage} = createClient({win, fetchFn: fetch, base: "http://127.0.0.1/"})
    el.contentWindow = {postMessage: (data, _origin, transfer) => onWindowMessage({source: win.parent, data, ports: transfer})}
    const hook = Object.assign(Object.create(IframeBridge), {
      el,
      pushEvent(event, _payload, onReply) {
        if (event === "frame_handshake" && onReply) onReply(LIVE.reply)
      }
    })
    hook.mounted()
    hooks.push(hook)
    el.dispatchEvent(new Event("load"))
    await eventually(() => api.canvas !== null)

    const started = Date.now()
    assert.deepEqual({...(await api.card(ACTS))}, {outcome: "cancelled"})
    assert.ok(Date.now() - started < 1000)
    assert.equal(hook.dropped, 1)
  })

  test("from a validation trial's frame a card is dropped and answered cancelled, and from an app's frame dropped", async () => {
    const validation = await frameOf({reply: VALIDATION.reply})
    await send(validation, "card", card(1))
    await eventually(() => validation.heard.some(({verb}) => verb === "card"))
    assert.deepEqual(forwarded(validation), [])
    assert.equal(validation.hook.dropped, 1)
    assert.deepEqual(
      validation.heard.filter(({verb}) => verb === "card"),
      [{v: 1, verb: "card", frame: CANVAS, args: {call: 1, outcome: "cancelled"}}]
    )

    const app = await frameOf({reply: {credential: LIVE.reply.credential}, app: true})
    await send(app, "card", card(1))
    // The positive control: the app's ready reaches the view.
    await send(app, "ready", {})
    assert.deepEqual(forwarded(app).map(({message}) => message.verb), ["ready"])
    assert.equal(app.hook.dropped, 1)
    await settle()
    assert.deepEqual(app.heard, [])
  })

  test("a key from a canvas or an app goes to the page's chord with no input, never to the view", async () => {
    for (const app of [false, true]) {
      const frame = await frameOf(app ? {reply: {credential: LIVE.reply.credential}, app: true} : {})
      const keys = []
      frame.el.addEventListener(FRAME_KEY_EVENT, (event) => keys.push([event.bubbles, event.detail]))

      // It is no event of the view's: it is heard on the frame's element.
      frame.port.postMessage({v: 1, verb: "key", frame: CANVAS, args: {direction: "previous"}})
      frame.port.postMessage({v: 1, verb: "key", frame: CANVAS, args: {direction: "next"}})
      await eventually(() => keys.length === 2)
      assert.deepEqual(keys, [[true, {direction: "previous"}], [true, {direction: "next"}]], `app ${app}`)
      assert.deepEqual(forwarded(frame), [], `app ${app}`)
    }
  })

  test("an app live but not shown sends no request, key or credential: the request is answered cancelled, naming no reason, the credential its prompt closed unsaved, the key reaches no chord; shown, each goes", async () => {
    const app = await frameOf({reply: {credential: LIVE.reply.credential}, app: true})
    const keys = []
    app.el.addEventListener(FRAME_KEY_EVENT, (event) => keys.push(event.detail.direction))
    const ask = (call) => ({...shellArgs("request"), call})
    const credential = {name: "weather-api"}

    app.el.wrapper.dataset.canvasShown = "false"
    await send(app, "request", ask(1))
    await send(app, "credential", credential)
    await send(app, "key", {direction: "next"})
    // The positive control: its title still reaches the view.
    await send(app, "title", {title: "Lisbon"})
    await settle()
    assert.deepEqual(forwarded(app).map(({message}) => message.verb), ["title"])
    assert.equal(app.hook.dropped, 3)
    assert.deepEqual(keys, [])
    assert.deepEqual(app.heard, [
      {v: 1, verb: "decided", frame: CANVAS, args: {call: 1, outcome: "cancelled"}},
      {v: 1, type: "cyfr:credential-closed", frame: CANVAS, saved: false}
    ])

    app.el.wrapper.dataset.canvasShown = "true"
    await send(app, "request", ask(2))
    await send(app, "credential", credential)
    app.port.postMessage({v: 1, verb: "key", frame: CANVAS, args: {direction: "next"}})
    await eventually(() => keys.length === 1)
    assert.deepEqual(forwarded(app).map(({message}) => message.verb), ["title", "request", "credential"])
    assert.deepEqual(keys, ["next"])
    assert.equal(app.hook.dropped, 3)
  })

  test("each of a canvas's other verbs goes with no input while it is shown and live; hidden, it is dropped and an open or a write answered cancelled, naming no reason", async () => {
    const prefs = LIVE.reply.canvas.prefs
    // Each verb's message, with its call when it has one, and its answer
    // when dropped.
    const verbs = [
      ["open", (call) => ({ref: "t:local.vault", call}), (call) => ["opened", {call, outcome: "cancelled"}]],
      ["prefs", (call) => ({...shellArgs("prefs"), call}), (call) => ["prefs", {call, outcome: "cancelled", ...prefs}]],
      ["show", () => shellArgs("show"), null],
      ["ask", () => shellArgs("ask"), null],
      ["settings", () => shellArgs("settings"), null]
    ]

    const frame = await frameOf()
    let call = 10
    for (const [verb, args] of verbs) {
      // Twice, one straight after the other.
      for (const _time of [1, 2]) {
        const before = forwarded(frame).length
        await send(frame, verb, args(++call))
        assert.equal(forwarded(frame).length, before + 1, `${verb}, shown`)
        assert.deepEqual(Object.keys(forwarded(frame).at(-1)), ["frame", "message"], verb)
      }
    }
    assert.deepEqual(frame.heard, [])
    assert.equal(frame.hook.dropped, 0)

    frame.el.wrapper.dataset.canvasShown = "false"
    for (const [verb, args, answer] of verbs) {
      frame.heard.splice(0)
      const before = forwarded(frame).length
      const number = ++call
      await send(frame, verb, args(number))
      await settle()

      assert.equal(forwarded(frame).length, before, `${verb}, hidden`)
      assert.deepEqual(
        frame.heard.map((message) => [message.verb, message.args]),
        answer ? [answer(number)] : [],
        `${verb}, hidden`
      )
    }
  })
})
