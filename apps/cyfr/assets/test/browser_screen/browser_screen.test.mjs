// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {BrowserScreen, COPY_MS, Channel, IN_FLIGHT, PAD, PART_BYTES, SAY_MS, SETTLE_MS, Typing, decode, encode} from "../../js/hooks/browser_screen.js"

const {screen: BOUNDS} = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/browser_frames.json", import.meta.url)))

// A page's clock, whose timers run as it is moved on.
function clock() {
  const timers = new Map()
  let at = 0
  let id = 0
  return {
    now: () => at,
    setTimeout: (fn, ms) => (timers.set(++id, [at + ms, fn]), id),
    clearTimeout: (timer) => timers.delete(timer),
    pass(ms) {
      const until = at + ms
      for (;;) {
        const due = [...timers].filter(([, [when]]) => when <= until).sort((a, b) => a[1][0] - b[1][0])[0]
        if (!due) break
        timers.delete(due[0])
        at = Math.max(at, due[1][0])
        due[1][1]()
      }
      at = until
    }
  }
}

const bytes = (...parts) => Uint8Array.from(parts)
const said = (push) => (push.typed_secret ? [...decode(push.typed_secret.screen)] : null)

function channel() {
  const env = clock()
  const pushed = []
  const one = new Channel("a1", (event, payload) => pushed.push({event, at: env.now(), ...payload}), env)
  return {env, pushed, one}
}

test("the page's bounds are the vectors' own", () => {
  assert.equal(PART_BYTES, BOUNDS.part_bytes)
  assert.equal(IN_FLIGHT, BOUNDS.in_flight)
})

test("what the person does goes at once, and what follows is gathered into about thirty messages a second", () => {
  const {env, pushed, one} = channel()
  one.send(bytes(1))
  assert.deepEqual(pushed.map(said), [[1]])
  for (let n = 0; n < 100; n++) {
    one.send(bytes(n))
    env.pass(1)
    one.let(pushed.filter((p) => p.typed_secret).length)
  }
  env.pass(SAY_MS)
  assert.deepEqual(pushed.flatMap(said), [1, ...Array(100).keys()])
  assert.ok(pushed.length <= 2 + 100 / SAY_MS + 1, `${pushed.length} messages in a tenth of a second`)
})

test("noVNC writes its next bytes into the same buffer, and each is sent as it was", () => {
  const {env, pushed, one} = channel()
  const buffer = new Uint8Array(4)
  for (const n of [7, 8, 9]) one.send(buffer.fill(n).subarray(0, 1))
  env.pass(SAY_MS)
  assert.deepEqual(pushed.flatMap(said), [7, 8, 9])
})

test("no more messages wait on the screen than it takes, each of at most a part, and all arrive in order", () => {
  const {env, pushed, one} = channel()
  const text = new Uint8Array(PART_BYTES * 6 + 5).map((_, n) => n % 251)
  one.send(text)
  env.pass(10_000)
  assert.equal(pushed.length, IN_FLIGHT)
  for (let n = 1; pushed.length < 7; n++) {
    one.let(n)
    env.pass(SAY_MS)
  }
  const parts = pushed.map(said)
  assert.ok(parts.every((part) => part.length <= PART_BYTES))
  assert.deepEqual(Uint8Array.from(parts.flat()), text)
})

test("the screen's bytes wait for noVNC, reach it in order, and are said to have been taken", () => {
  const {env, pushed, one} = channel()
  one.take(1, encode(bytes(1, 2)))
  one.take(2, encode(bytes(255)))
  env.pass(1000)
  assert.deepEqual(pushed, [])
  const got = []
  one.onmessage = ({data}) => got.push([...new Uint8Array(data)])
  one.deliver()
  assert.deepEqual(got, [[1, 2], [255]])
  assert.deepEqual(pushed.map(({event, screen, taken}) => ({event, screen, taken})), [{event: "browser_say", screen: "a1", taken: 2}])
  env.pass(1000)
  assert.equal(pushed.length, 1)
})

test("a connection that ended says nothing more", () => {
  const {env, pushed, one} = channel()
  let closed = 0
  one.onclose = () => closed++
  one.send(bytes(1))
  one.send(bytes(2))
  one.close()
  one.send(bytes(3))
  env.pass(1000)
  assert.deepEqual(pushed.map(said), [[1]])
  assert.equal(closed, 1)
})

// ————— what the person types —————

// A text area, and noVNC's keyboard over it: `down` and `up` are a press as
// the browser reports it and as the keyboard would hand it on.
function typing({mac = false} = {}) {
  const listeners = {}
  const area = {
    value: "",
    addEventListener: (name, fn) => (listeners[name] = [...(listeners[name] || []), fn]),
    removeEventListener: (name, fn) => (listeners[name] = listeners[name].filter((f) => f !== fn)),
    setSelectionRange(from, to) { this.caret = [from, to] }
  }
  const sent = []
  const rfb = {
    sendKey: (keysym, code, down) => sent.push(down === undefined ? `press ${keysym.toString(16)}` : `${down ? "down" : "up"} ${keysym.toString(16)}`),
    clipboardPasteFrom: (text) => sent.push(`clip ${text}`)
  }
  class Keyboard {
    constructor() { hand.keyboard = this }
    grab() {}
    ungrab() {}
  }
  const hand = {}
  const it = new Typing(area, rfb, Keyboard, mac)
  const fire = (name, event = {}) => {
    const e = {stopped: false, prevented: false, stopImmediatePropagation() { this.stopped = true }, preventDefault() { this.prevented = true }, ...event}
    for (const fn of listeners[name] || []) fn(e)
    return e
  }
  // The browser puts `text` in the area as the person's keyboard gives it.
  const input = (value, isComposing = false) => ((area.value = PAD + value), fire("input", {isComposing}))
  const press = (keysym, code, down = true) => hand.keyboard.onkeyevent(keysym, code, down)
  return {area, sent, fire, input, press, it}
}

test("a printable key goes as what it types, on whatever keyboard the person has", () => {
  const {sent, press} = typing()
  press(0x41, "KeyQ")
  press(0x41, "KeyQ", false)
  assert.deepEqual(sent, ["down 41", "up 41"])
})

test("a Mac's Command is the screen's Control", () => {
  const {sent, press} = typing({mac: true})
  press(0xffeb, "MetaLeft")
  press(0x61, "KeyA")
  assert.deepEqual(sent, ["down ffe3", "down 61"])
})

test("plain text a phone's keyboard gives is typed as keys, and any other through the clipboard", () => {
  const {sent, input} = typing()
  input("hi~")
  assert.deepEqual(sent, ["press 68", "press 69", "press 7e"])
  sent.length = 0
  input("é")
  assert.deepEqual(sent, ["clip é", "down ffe3", "press 76", "up ffe3"])
})

test("a word a phone's keyboard composes is typed as it grows, and corrected as it changes", () => {
  const {sent, input, fire} = typing()
  input("th", true)
  input("the", true)
  input("tea", true)
  fire("compositionend")
  assert.deepEqual(sent, ["press 74", "press 68", "press 65", "press ff08", "press ff08", "press 65", "press 61"])
})

test("a word chosen from an input method's list goes once it is chosen, and only then", () => {
  const {sent, input, fire, area} = typing()
  input("に", true)
  input("にほ", true)
  assert.deepEqual(sent, [])
  area.value = PAD + "日本"
  fire("compositionend")
  assert.deepEqual(sent, ["clip 日本", "down ffe3", "press 76", "up ffe3"])
})

test("a phone's delete in a field that looks empty deletes on the screen", () => {
  const {sent, area, fire} = typing()
  area.value = PAD.slice(1)
  fire("input", {isComposing: false})
  assert.deepEqual(sent, ["press ff08"])
  assert.equal(area.value, PAD)
})

test("a paste goes as the clipboard and Control+V, the Control the person holds counted", () => {
  const {sent, press, fire} = typing()
  press(0xffe3, "ControlLeft")
  const key = fire("keydown", {key: "v", ctrlKey: true})
  assert.equal(key.stopped, true)
  assert.equal(key.prevented, false)
  fire("paste", {clipboardData: {getData: () => "correct horse"}})
  assert.deepEqual(sent, ["down ffe3", "clip correct horse", "press 76"])
})

test("a key held as the page loses the keyboard is let go on the screen", () => {
  const {sent, press, fire} = typing()
  press(0xffe1, "ShiftLeft")
  fire("blur")
  assert.deepEqual(sent, ["down ffe1", "up ffe1"])
})

test("nothing the person typed stays in the page", () => {
  const {area, input, it} = typing()
  input("secret")
  assert.equal(area.value, PAD)
  it.end()
  assert.equal(area.value, "")
})

// ————— the hook —————

// The view the server draws, and a page that has one browser at most.
function view(over = {}) {
  const env = {...clock(), mac: () => false, wrote: [], ...over}
  env.watchSize = (_el, changed) => ((env.resized = changed), () => (env.resized = null))
  env.writeText ??= async (text) => env.wrote.push(text)
  const clients = []
  class RFB {
    constructor(target, channel) { Object.assign(this, {target, channel, on: {}}); clients.push(this) }
    addEventListener(name, fn) { this.on[name] = fn }
    sendKey() {}
    clipboardPasteFrom(text) { this.pasted = text }
    disconnect() { this.gone = true; this.on.disconnect?.() }
  }
  class Keyboard { grab() {} ungrab() {} }
  env.load ??= async () => ({RFB, Keyboard})
  const element = () => ({handlers: {}, addEventListener(name, fn) { this.handlers[name] = fn }, removeEventListener() {}})
  const screen = {...element(), clientWidth: 0, clientHeight: 0}
  const area = {...element(), value: "", setSelectionRange() {}, focus() { this.focused = true }, blur() {}}
  const line = {textContent: ""}
  const el = {
    ...element(),
    dataset: {client: "/assets/novnc.js", stream: "closed"},
    querySelector: (what) => ({"[data-browser-screen]": screen, textarea: area, "[data-browser-said]": line})[what] ?? null
  }
  const pushed = []
  const events = {}
  const hook = Object.assign(Object.create(BrowserScreen(env)), {
    el,
    pushEvent: (event, payload) => pushed.push([event, payload]),
    handleEvent: (name, fn) => (events[name] = fn)
  })
  hook.mounted()
  const show = async (name) => {
    if (name) el.dataset.screen = name
    else delete el.dataset.screen
    hook.updated()
    await new Promise(setImmediate)
  }
  const act = async (name) => {
    const button = {dataset: {browserAct: name}}
    area.focused = false
    el.handlers.click({target: {closest: () => button}})
    await new Promise(setImmediate)
  }
  // The view shows the screen in state `stream`, which stands at that size.
  const stands = (stream, width, height) => {
    el.dataset.stream = stream
    Object.assign(screen, {clientWidth: width, clientHeight: height})
    hook.updated()
    env.resized()
  }
  return {env, hook, clients, pushed, events, show, act, screen, area, line, stands}
}

test("the page follows the connection the view names, and takes nothing of another", async () => {
  const {clients, events, show} = view()
  await show("a1")
  assert.equal(clients.length, 1)
  const got = []
  clients[0].channel.onmessage = ({data}) => got.push([...new Uint8Array(data)])
  events.browser_screen({screen: "a0", n: 1, bytes: encode(bytes(9))})
  events.browser_screen({screen: "a1", n: 1, bytes: encode(bytes(1))})
  assert.deepEqual(got, [[1]])
  await show("a2")
  assert.equal(clients[0].gone, true)
  assert.equal(clients.length, 2)
  await show(null)
  assert.equal(clients[1].gone, true)
})

test("the view hears how large the screen stands at once, and again once a change has settled", () => {
  const {env, pushed, stands, hook} = view()
  stands("closed", 620, 522)
  assert.deepEqual(pushed, [])
  stands("starting", 0, 0)
  assert.deepEqual(pushed, [])
  stands("starting", 620, 522)
  assert.deepEqual(pushed, [["browser_view", {width: 620, height: 522}]])

  // A corner dragged for a second is said once, where it was let go.
  for (let width = 621; width <= 640; width++) {
    stands("showing", width, 522)
    env.pass(50)
  }
  assert.equal(pushed.length, 1)
  env.pass(SETTLE_MS)
  assert.deepEqual(pushed.slice(1), [["browser_view", {width: 640, height: 522}]])

  // Dragged and put back, hidden for a moment, or drawn again: nothing new.
  stands("showing", 700, 522)
  stands("showing", 640, 522)
  stands("showing", 0, 0)
  hook.updated()
  env.pass(SETTLE_MS * 2)
  assert.equal(pushed.length, 2)

  // Put away and opened again, it is said at once.
  stands("closed", 0, 0)
  stands("starting", 6000, 522)
  assert.deepEqual(pushed.slice(2), [["browser_view", {width: 4096, height: 522}]])

  // Waiting for a page it shows none, and says its size once one is asked for.
  stands("waiting", 640, 522)
  stands("waiting", 0, 0)
  env.pass(SETTLE_MS)
  assert.equal(pushed.length, 3)
  stands("starting", 640, 522)
  assert.deepEqual(pushed.slice(3), [["browser_view", {width: 640, height: 522}]])
})

test("a screen whose size changes keeps the connection that draws it", async () => {
  const {env, clients, pushed, show, stands} = view()
  stands("showing", 620, 522)
  await show("a1")
  stands("showing", 366, 650)
  env.pass(SETTLE_MS)
  assert.deepEqual(pushed.at(-1), ["browser_view", {width: 366, height: 650}])
  await show("a1")
  assert.equal(clients.length, 1)
  assert.equal(clients[0].gone, undefined)

  // One that ended is drawn no more, whatever the view shows next.
  await show(null)
  assert.equal(clients[0].gone, true)
})

test("a screen noVNC cannot draw is said to have failed, and one the page let go of is not", async () => {
  const {clients, pushed, show} = view()
  await show("a1")
  clients[0].on.disconnect()
  assert.deepEqual(pushed, [["browser_failed", {screen: "a1"}]])
  await show("a2")
  await show(null)
  assert.equal(pushed.length, 1)
})

test("a client that does not load is said to have failed", async () => {
  const {pushed, show} = view({load: async () => { throw new Error("gone") }})
  await show("a1")
  assert.deepEqual(pushed, [["browser_failed", {screen: "a1"}]])
})

test("what Aqua's browser copies is the person's own copy only just after they pressed", async () => {
  const {env, clients, screen, show} = view()
  await show("a1")
  const copied = (text) => clients[0].on.clipboard({detail: {text}})
  env.pass(COPY_MS + 1)
  copied("a page's own")
  assert.deepEqual(env.wrote, [])
  screen.handlers.pointerdown()
  copied("the person's")
  assert.deepEqual(env.wrote, ["the person's"])
})

test("the Paste button pastes what the person copied, the next key going there too, and says so when their browser does not let it", async () => {
  const {clients, act, area, line, show} = view({readText: async () => "correct horse"})
  await show("a1")
  await act("paste")
  assert.equal(clients[0].pasted, "correct horse")
  assert.equal(area.focused, true)
  assert.equal(line.textContent, "")

  const refused = view({readText: async () => { throw new Error("denied") }})
  await refused.show("a1")
  await refused.act("paste")
  assert.equal(refused.line.textContent, "This browser did not let the page read what you copied.")
  // It stands over the screen, so it goes with their next press there.
  refused.screen.handlers.pointerdown()
  assert.equal(refused.line.textContent, "")
})
