// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The chooser cyfr serves (internal/desktop/assets): its own script,
// run over the elements its own page has. In the app (#on=app) it connects
// the CYFR remembered by itself and goes nowhere, since one open is main's
// to show. On a box's screen (#on=box) it goes on to the device's pages by
// itself, and stays, with its way on, while it has a notice to show. Main's
// address may name a CYFR the rail selected, which it connects to, or the
// way to set up CYFR on this computer.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"
import vm from "node:vm"

import {initial, step} from "../src/states.js"

const asset = (name) => readFileSync(new URL(`../../internal/desktop/assets/${name}`, import.meta.url), "utf8")
const script = asset("chooser.js")
const page = asset("chooser.html")
// The QR code reader the page's one script carries before the chooser's own
// (bootstrap.go).
const reader = asset("jsqr.js")
assert.ok(script && page && reader, "the chooser's script and page, and its code reader")
// cyfr's drawing of a setup link as long as a real one (link_code.json).
const vector = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/link_code.json", import.meta.url), "utf8"))
// An invitation at a CYFR's browser address, as its page draws it.
const invitationAt = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/invitation_qr.json", import.meta.url), "utf8"))
  .codes.map((c) => c.link).find((l) => l.startsWith("https://"))

// The page's elements marked for the code reader (data-reader), each as
// its extent in the page, its opening tag to its own closing tag.
const readerMarks = [...page.matchAll(/<([a-z]+)\b[^>]*\bdata-reader\b[^>]*>/g)].map((m) => {
  const tag = new RegExp(`<(/?)${m[1]}\\b[^>]*>`, "g")
  tag.lastIndex = m.index + m[0].length
  for (let depth = 1, t; (t = tag.exec(page));) if ((depth += t[1] ? -1 : 1) === 0) return [m.index, t.index + t[0].length]
  throw new Error(`the ${m[1]} marked for the reader is never closed`)
})
assert.ok(readerMarks.length > 0, "the reader's elements are marked")
// The page's words, as a person reads them: a span is part of its sentence.
const words = (html) => html.replace(/<\/?span[^>]*>/g, "").replace(/<[^>]+>/g, " ").replace(/\s+/g, " ").trim()

const HOME = "https://cyfr.example.com"
const UNLEFT = "The CYFR you left did not let go in time, so the app started again and opened nothing. Choose a CYFR on the left to open it."
const UNANSWERED = `The CYFR at ${HOME} did not answer.`
const OPEN = {cyfr: HOME, next: "/"}
// Where the chooser is, as main says it in its address: the app, or a
// box's screen.
const APP = "#on=app"
const BOX = "#on=box"

// The chooser opened with `notice` while cyfr answers `state`: its
// elements, each as hidden as the page starts it, and where it went. Its
// document came by a navigation of `type`, at an entry of the history that
// holds `saved`. The page holds no credential: main adds the run token to
// its requests, so what the page stores, sends and names is recorded
// (stored, bodies, headers) to show none of it is one.
// The code reader's engine, stood in for: `camera` is the camera the
// engine offers (null: none at all), refusing with the error named
// `refuse`, and `decoder`, when given, reads codes in place of the
// vendored one. A file a test gives the page is {name, size, picture},
// its picture {width, height, pixels} as the engine decodes it, or none
// for a file that is no picture.
async function chooser(notice, state, connected = OPEN, hash = APP + (notice ? `&notice=${notice}` : ""),
  {type = "navigate", saved = null, docker = [], setup = {}, refused = {}, copy = true, camera = null, decoder = null} = {}) {
  const elements = new Map(), text = new Map()
  for (const [tag, id] of page.matchAll(/<[a-z0-9]+\b[^>]*\bid="([a-z]+)"[^>]*>/g)) {
    // getElementById answers the first element with an id, as here.
    if (elements.has(id)) continue
    const listeners = {}
    elements.set(id, {hidden: /\shidden[\s>]/.test(tag), textContent: "", value: "", onclick: null,
      addEventListener: (type, f) => { listeners[type] = f },
      fire: (type) => listeners[type]?.({preventDefault() {}}),
      // The file chooser opened, and the video element's stream and frame.
      click() { this.clicked = (this.clicked ?? 0) + 1 },
      files: [], srcObject: null, videoWidth: 0, videoHeight: 0,
      selected: false,
      select() { this.selected = true },
      // A paste as the browser makes it: the page's listener first, then,
      // unless it prevented that or the field is disabled, the text put in
      // place of what is selected, or else at the caret, which a click past
      // the address filled in leaves at its end.
      paste(text, {disabled = false} = {}) {
        let prevented = false
        this.selected = false
        listeners.paste?.({clipboardData: {getData: (kind) => kind === "text/plain" ? text : ""}, preventDefault() { prevented = true }})
        if (prevented || disabled) return
        this.value = this.selected ? text : this.value + text
        listeners.input?.({})
      },
      // A key typed into it, as the engine puts it there.
      type(text) {
        this.value += text
        listeners.input?.({})
      },
      children: [], replaceChildren(...c) { this.children = c },
      // Text and elements put after what it holds, as the engine appends them.
      append(...c) {
        for (const x of c) {
          if (typeof x !== "string") this.children.push(x)
          text.set(this, text.get(this) + (typeof x === "string" ? x : x.textContent))
        }
      }})
    // Its words: setting them, as the engine does, takes its children away.
    const e = elements.get(id)
    text.set(e, "")
    Object.defineProperty(e, "textContent", {get: () => text.get(e), set: (v) => { text.set(e, String(v)); e.children = [] }})
  }
  // What the page makes of an answer (Ways in's kinds): an element with its
  // children, made by no list of the page's own.
  const made = (tag) => tag === "canvas" ? canvas() : ({tag, hidden: false, textContent: "", children: [], attributes: {}, append(...c) { this.children.push(...c) },
    setAttribute(k, v) { this.attributes[k] = String(v) }, addEventListener() {}})
  // A canvas the reader draws a picture or a frame on and reads back: what
  // was drawn at its own size, or nothing where it was drawn smaller, each
  // read's size recorded (went.read).
  const canvas = () => {
    const c = {tag: "canvas", width: 0, height: 0, getContext: () => ({
      drawImage(from, _x, _y, w, h) { c.from = from; went.read.push([w, h]) },
      getImageData(_x, _y, w, h) {
        const whole = c.from.pixels && w === (c.from.width ?? c.from.videoWidth) && h === (c.from.height ?? c.from.videoHeight)
        return {data: whole ? c.from.pixels : new Uint8ClampedArray(w * h * 4)}
      }
    })}
    return c
  }
  const went = {byItself: [], pressed: [], asked: []}
  const stored = new Map()
  went.stored = stored
  went.bodies = []
  went.headers = []
  // The page's timers, run only as a test says (wait).
  went.timers = []
  // What the page writes to the clipboard; `copy` refuses it when false.
  went.copied = []
  // The files the engine was asked to open, the sizes the reader read at,
  // what the camera was asked for and its tracks, and the listeners of the
  // document and the window.
  Object.assign(went, {opened: [], read: [], cameraAsked: [], tracks: [], on: {}, onWindow: {}})
  const mediaDevices = camera && {getUserMedia: async (asked) => {
    went.cameraAsked.push(asked)
    if (camera.refuse) throw Object.assign(new Error("refused"), {name: camera.refuse})
    const track = {kind: "video", stopped: false, stop() { this.stopped = true }}
    went.tracks.push(track)
    return {getTracks: () => [track]}
  }}
  // The elements marked for the reader, found as the page finds them; one
  // removed takes every element inside it out of the page with it.
  went.removed = []
  const marked = readerMarks.map(([from, to]) => ({remove() {
    went.removed.push([from, to])
    for (const [, id] of page.slice(from, to).matchAll(/\bid="([a-z]+)"/g)) elements.delete(id)
  }}))
  const document = {getElementById: (id) => elements.get(id), createElement: made, createElementNS: (_ns, tag) => made(tag),
    querySelectorAll: (selector) => selector === "[data-reader]" ? marked : [],
    hidden: false, addEventListener: (type, f) => { went.on[type] = f }}
  went.document = document
  const context = vm.createContext({
    navigator: {clipboard: {writeText: async (text) => {
      if (copy === false) throw new Error("refused")
      went.copied.push(text)
    }}, ...(mediaDevices ? {mediaDevices} : {})},
    createImageBitmap: async (file) => {
      went.opened.push(file.name)
      if (!file.picture) throw new Error("The source image could not be decoded.")
      return {...file.picture, close() {}}
    },
    addEventListener: (type, f) => { went.onWindow[type] = f },
    setTimeout: (f, ms) => { const t = {f, ms}; went.timers.push(t); return t },
    clearTimeout: (t) => { went.timers = went.timers.filter((x) => x !== t); went.cleared = [...(went.cleared ?? []), t] },
    URLSearchParams,
    document,
    sessionStorage: {getItem: (k) => stored.get(k) ?? null, setItem: (k, v) => stored.set(k, v)},
    history: {state: saved, replaceState: (entry, _title, to) => { went.entry = entry; went.address = to }},
    performance: {getEntriesByType: () => [{type}]},
    location: {pathname: "/bootstrap/", hash,
      replace: (to) => went.byItself.push(to), assign: (to) => went.pressed.push(to)},
    fetch: async (path, init) => {
      const {epoch, ...body} = JSON.parse(init.body)
      went.bodies.push(JSON.parse(init.body))
      went.headers.push(init.headers)
      // The epoch the page was shown in, which every request carries.
      went.epochs = [...(went.epochs ?? []), epoch]
      if (path !== "/bootstrap/state") went.asked.push([path, body])
      // cyfr's refusals, `refused[path]` answers in turn (a status each)
      // before it answers OK.
      const status = refused[path]?.shift()
      if (status) return {ok: false, status, json: async () => ({})}
      const answer = path === "/bootstrap/state" ? state : path === "/bootstrap/docker" ? docker.shift() : setup[path] ? setup[path].shift() : connected
      return {ok: true, status: 200, json: async () => structuredClone(await answer)}
    }
  })
  vm.runInContext(reader, context)
  if (decoder) context.jsQR = decoder
  vm.runInContext(script, context)
  await settled()
  return {$: (id) => elements.get(id), went}
}

const settled = () => new Promise((resolve) => setImmediate(resolve))
// The page's next timer run, after the time it waits; null with none.
async function wait(went) {
  const t = went.timers.shift()
  if (!t) return null
  t.f()
  await settled()
  return t.ms
}
// The chooser that `went` showed, reloaded.
const reload = (went, state = OPEN) => chooser("", state, OPEN, new URL(went.address, "http://127.0.0.1:7340").hash,
  {type: "reload", saved: went.entry})

test("on a box's screen, with a notice to show, the chooser stays, says it, and offers its way on to the device's pages", async () => {
  for (const [notice, words] of [[`unanswered ${HOME}`, UNANSWERED], ["unleft", UNLEFT], [`unanswered ${HOME},unleft`, `${UNANSWERED} ${UNLEFT}`],
    ["nothing-it-knows,unleft", UNLEFT]]) {
    const {$, went} = await chooser("", OPEN, OPEN, `${BOX}&notice=${notice}`)
    assert.deepEqual(went.byItself, [], notice)
    assert.deepEqual(went.asked, [], "it connects nothing by itself")
    assert.equal($("notice").textContent, words)
    assert.deepEqual([$("choose").hidden, $("road").hidden, $("words").hidden], [true, false, false], notice)
    assert.equal($("open").textContent, HOME)
    $("words").onclick()
    assert.deepEqual(went.pressed, ["/"], "Use this device's key goes on")
  }
})

test("a reload of a chooser that stays keeps its notice, and its address never keeps the token", async () => {
  const first = await chooser("", OPEN, OPEN, `${BOX}&notice=unanswered ${HOME},unleft`)
  assert.doesNotMatch(first.went.address, /token/)
  const again = await reload(first.went)
  assert.deepEqual(again.went.byItself, [], "the reload did not move on")
  assert.equal(again.$("notice").textContent, `${UNANSWERED} ${UNLEFT}`)
  assert.equal((await chooser("", OPEN)).went.address, "/bootstrap/", "with none, the bare address")
})

test("on a box's screen, with no notice to show, the chooser moves on by itself", async () => {
  for (const notice of ["", "nothing-it-knows"]) {
    const {$, went} = await chooser("", OPEN, OPEN, BOX + (notice ? `&notice=${notice}` : ""))
    assert.deepEqual(went.byItself, ["/"], notice)
    assert.equal($("notice").textContent, "")
    assert.equal($("road").hidden, true, notice)
  }
})

test("in the app the chooser goes nowhere, whatever cyfr answers: a CYFR open is main's to show", async () => {
  for (const [state, hash] of [[OPEN, APP], [{cyfr: HOME, resume: HOME}, APP], [{cyfr: HOME}, `${APP}&connect=${encodeURIComponent(HOME)}`]]) {
    const {$, went} = await chooser("", state, OPEN, hash)
    if (state.next) assert.deepEqual(went.asked, [], "one open already")
    $("connect").fire("submit")
    await settled()
    assert.deepEqual(went.asked.at(-1), ["/bootstrap/connect", {address: HOME}])
    assert.deepEqual([went.byItself, went.pressed], [[], []], hash)
    assert.equal($("notice").textContent, "Connecting…", "which it says until main shows it")
  }
})

test("a link's CYFR this computer keeps that lets it in no more shows its request when it is connected to again, and goes on once it is let in", async () => {
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const open = {cyfr: PRIVATE, next: "/"}
  const join = {cyfr: PRIVATE, join: {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z"}}
  for (const [hash, on] of [[APP, []], [BOX, ["/"]]]) {
    const at = `${hash}&connect=${encodeURIComponent(PRIVATE)}`
    const {$, went} = await chooser("", {cyfr: PRIVATE}, open, at, {setup: {"/bootstrap/connect": [join, join, open]}})
    assert.deepEqual([$("join").hidden, $("road").hidden, $("choose").hidden], [false, true, true], hash)
    assert.deepEqual([$("request").textContent, $("check").textContent], [join.join.request, "fedcba98"])
    assert.equal(await wait(went), 3000, "asked again after three seconds")
    assert.deepEqual(went.asked.at(-1), ["/bootstrap/connect", {again: true, address: PRIVATE, kept: true}])
    assert.deepEqual([went.byItself, went.pressed], [[], []], "nothing of it loads before it lets this computer in")
    await wait(went)
    assert.deepEqual([went.byItself, went.timers], [on, []], `${hash}: ${on.length ? "on to the device's pages" : "main's to show"}`)

    const left = await chooser("", {cyfr: PRIVATE}, open, at, {setup: {"/bootstrap/connect": [join]}})
    left.$("unjoin").fire("click")
    await settled()
    assert.deepEqual([left.$("join").hidden, left.$("road").hidden, left.$("choose").hidden], [true, true, false], "Cancel shows Connect again")
    await wait(left.went)
    assert.deepEqual([left.went.byItself, left.went.asked.length], [[], 2], "and asks no more")
  }
})

// The request's page asks again by itself only while what it is told is
// the request: an answer that is none, the CYFR's refusal of a computer its
// link let through, ends its asking, so its own asks never outrun the
// CYFR's bounds (desktop/link.go connectLink).
test("the request's page asks no more by itself once an ask is answered with anything but the request", async () => {
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {cyfr: PRIVATE, join: {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z"}}
  const refused = {cyfr: PRIVATE, error: "This CYFR has not let you in. Whoever runs it can let you in."}
  const {$, went} = await chooser("", {}, join, APP, {setup: {"/bootstrap/connect": [join, refused]}})
  $("address").value = "cyfr://link/1/4000/tcabc"
  $("connect").fire("submit")
  await settled()
  assert.equal(await wait(went), 3000, "asked again after three seconds")
  assert.deepEqual([$("join").hidden, $("notice").textContent, went.timers, went.asked.length], [true, refused.error, [], 2])
})

test("a reload and the history keep where main said the chooser is, and the address keeps nothing", async () => {
  for (const [hash, byItself] of [[BOX, ["/"]], [APP, []]]) {
    const first = await chooser("", OPEN, OPEN, hash)
    assert.equal(first.went.address, "/bootstrap/")
    for (const type of ["reload", "back_forward"]) {
      const again = await chooser("", OPEN, OPEN, "", {type, saved: first.went.entry})
      assert.deepEqual(again.went.byItself, byItself, `${hash}: ${type}`)
      assert.equal(again.$("here").hidden, hash === BOX, `${hash}: ${type}: a box's screen sets nothing up`)
    }
  }
  const said = await chooser("", OPEN, OPEN, "")
  assert.deepEqual(said.went.byItself, [], "an address that says neither goes nowhere")
})

test("as the app starts the CYFR remembered connects by itself, and main shows it", async () => {
  const {$, went} = await chooser("", {cyfr: HOME, resume: HOME}, OPEN)
  await settled()
  assert.deepEqual(went.asked, [["/bootstrap/connect", {address: HOME, kept: true}]], "a press of the CYFR kept, which adds none")
  assert.deepEqual([went.byItself, went.pressed], [[], []], "the window is main's to load")
  assert.equal($("road").hidden, true, "and no way on shows meanwhile")
})

// On a box's screen the press of the CYFR selected last goes on to the
// device's pages, which ask for the PIN or the passphrase.
test("on a box's screen the CYFR selected last is pressed by itself, and goes on to the device's pages", async () => {
  const {went} = await chooser("", {cyfr: HOME, resume: HOME}, OPEN, BOX)
  assert.deepEqual(went.asked, [["/bootstrap/connect", {address: HOME, kept: true}]], "a press of the CYFR kept")
  assert.deepEqual(went.byItself, ["/"])
})

// A last that fails opens nothing else: the chooser says why, beside the
// rail's list, and Try again presses that same CYFR once more; a Connect
// the person makes is theirs.
test("a CYFR selected last that does not open says why, and Try again presses it again", async () => {
  for (const hash of [APP, BOX]) {
    const NOT_RUNNING = "The CYFR in /home/ada/cyfr is not running."
    const {$, went} = await chooser("", {cyfr: HOME, resume: HOME}, {error: NOT_RUNNING}, hash)
    assert.equal($("notice").textContent, NOT_RUNNING, hash)
    assert.deepEqual(shownOf($), ["choose", "reopen"], `${hash}: Connect and Try again`)
    assert.deepEqual([went.byItself, went.pressed], [[], []], `${hash}: nothing else opens`)
    $("reopen").onclick()
    await settled()
    assert.deepEqual(went.asked, [["/bootstrap/connect", {address: HOME, kept: true}], ["/bootstrap/connect", {address: HOME, kept: true}]], hash)
    $("connect").fire("submit")
    await settled()
    assert.equal($("reopen").hidden, true, `${hash}: the person's Connect hides Try again`)
    assert.deepEqual(went.asked.at(-1), ["/bootstrap/connect", {address: HOME}], hash)
  }
})

// A CYFR this computer keeps that does not answer now (retry) is tried again
// by the app every three seconds until it opens, its name alone on the page
// beside what it said; on a box's screen the person presses Try again.
const SILENT = {cyfr: HOME, error: `The CYFR at ${HOME} did not answer.`, retry: true}
const KEPT = ["/bootstrap/connect", {address: HOME, kept: true}]
const shownOf = ($) => ["choose", "wait", "road", "join", "setup", "reach", "reopen"].filter((id) => !$(id).hidden)

test("in the app a CYFR kept is opened with its name alone on the page, and one that does not answer is tried again every three seconds until it opens, whichever way its press came", async () => {
  for (const [state, hash, next] of [[{cyfr: HOME, resume: HOME, name: "The studio"}, APP, undefined], [{name: "The studio"}, `${APP}&connect=${encodeURIComponent(HOME)}`, HOME]]) {
    const {$, went} = await chooser("", state, OPEN, hash, {setup: {"/bootstrap/connect": [SILENT, SILENT, OPEN]}})
    assert.equal(went.bodies[0].address, next, "cyfr is asked what it calls the one main names")
    assert.deepEqual(went.asked, [KEPT], hash)
    for (const asks of [2, 3]) {
      assert.deepEqual([shownOf($), $("which").textContent], [["wait"], "The studio"], "nothing to press meanwhile")
      assert.equal($("notice").textContent, `${SILENT.error} The app keeps trying.`)
      assert.equal(await wait(went), 3000)
      assert.equal(went.asked.length, asks)
      assert.deepEqual(went.asked.at(-1), KEPT, "the same press again")
    }
    assert.deepEqual([went.timers, went.byItself], [[], []], "open, it is main's to show, and is tried no more")
  }
})

test("what a CYFR that does not answer said stands while it is tried again", async () => {
  const held = Promise.withResolvers()
  const {$, went} = await chooser("", {cyfr: HOME, resume: HOME, name: "The studio"}, OPEN, APP, {setup: {"/bootstrap/connect": [SILENT, held.promise]}})
  await wait(went)
  assert.equal(went.asked.length, 2, "asked again, not answered")
  assert.equal($("notice").textContent, `${SILENT.error} The app keeps trying.`)
})

test("a CYFR that answered a refusal, and any on a box's screen, is tried again by the person alone", async () => {
  const {retry, ...refusal} = SILENT
  assert.ok(retry)
  for (const [why, hash, said] of [["a refusal", APP, refusal], ["a box's screen", BOX, SILENT]]) {
    const {$, went} = await chooser("", {cyfr: HOME, resume: HOME}, said, hash)
    assert.deepEqual([went.timers, $("notice").textContent, $("reopen").hidden], [[], SILENT.error, false], why)
  }
})

test("a Connect the person makes leaves the opening to main in the app, and goes on to the device's pages on a box's screen", async () => {
  for (const [hash, on] of [[APP, []], [BOX, ["/"]]]) {
    const {$, went} = await chooser("", {cyfr: HOME}, OPEN, hash)
    assert.deepEqual(went.asked, [], "nothing by itself")
    $("connect").fire("submit")
    await settled()
    assert.deepEqual(went.asked, [["/bootstrap/connect", {address: HOME}]], "the person's Connect, the one way to add a CYFR, is no press of one kept")
    assert.deepEqual([went.byItself, went.pressed], [on, []], hash)
  }
})

// The run token is main's, added to the page's requests as their header:
// the page keeps nothing in storage, and names no token in a body or a
// header of its own.
test("the chooser's page holds no credential: it stores nothing and sends no token", async () => {
  const {$, went} = await chooser("", {cyfr: HOME}, {error: "It did not answer."}, APP)
  $("connect").fire("submit")
  await settled()
  $("connect").fire("submit")
  await settled()
  assert.deepEqual([...went.stored], [])
  assert.equal(went.bodies.length, 3)
  assert.ok(went.bodies.every((b) => !Object.keys(b).some((k) => /token/i.test(k))), "no token in a body")
  assert.deepEqual(went.headers.map((h) => JSON.stringify(h)), Array(3).fill('{"Content-Type":"application/json"}'), "no header but its type")
})

test("with a notice to show the chooser connects nothing by itself", async () => {
  for (const hash of [APP, BOX]) {
    const {$, went} = await chooser("", {cyfr: HOME, resume: HOME}, OPEN, hash + "&notice=unleft")
    assert.equal($("notice").textContent, UNLEFT, hash)
    assert.deepEqual([went.asked, went.byItself], [[], []], hash)
  }
})

test("a CYFR main's address names is connected to, in place of the one remembered, and the address keeps none", async () => {
  const BOB = "https://bob.example:8443"
  for (const hash of [`${APP}&connect=${encodeURIComponent(BOB)}`, `${BOX}&connect=${encodeURIComponent(BOB)}`]) {
    const {$, went} = await chooser("", {cyfr: HOME, resume: HOME}, {cyfr: BOB}, hash)
    assert.deepEqual(went.asked, [["/bootstrap/connect", {address: BOB, kept: true}]], `${hash}: a row's press, which adds none`)
    assert.equal($("address").value, BOB)
    assert.equal(went.address, "/bootstrap/", "the address keeps none")
    const again = await reload(went)
    assert.deepEqual(again.went.asked, [], "a reload connects nothing")
  }
})

test("an address or link pasted into Connect, which holds the CYFR shown, takes its place and is the one connected to", async () => {
  const BOB = "https://bob.example:8443"
  for (const pasted of [BOB, "cyfr://link/1/4000/tcabc", "bob.example"]) {
    const {$, went} = await chooser("", {cyfr: HOME})
    assert.equal($("address").value, HOME, "the CYFR shown is filled in")
    $("address").paste(pasted)
    assert.equal($("address").value, pasted)
    $("connect").fire("submit")
    await settled()
    assert.deepEqual(went.asked, [["/bootstrap/connect", {address: pasted}]], pasted)
  }
})

// The list's + (way=add) is to add a CYFR: its field is empty, whatever CYFR
// this computer last opened.
test("Connect at the list's + is empty, the CYFR last opened filled in nowhere", async () => {
  const {$, went} = await chooser("", {cyfr: HOME}, OPEN, APP + "&way=add")
  assert.deepEqual([$("choose").hidden, $("address").value, went.asked], [false, "", []])
})

// Pressed as the app starts, before its first page went on by itself to the
// CYFR last opened, or on a box's screen to This box: the page is Connect's
// all the same, and goes on to neither.
test("the list's + opens nothing by itself, however soon it is pressed", async () => {
  for (const [state, on] of [[{cyfr: HOME, resume: HOME}, APP], [{cyfr: HOME, resume: HOME}, BOX], [{resume_box: true}, BOX]]) {
    const {$, went} = await chooser("", state, OPEN, on + "&way=add")
    assert.deepEqual([$("choose").hidden, $("wait").hidden, went.asked], [false, true, []], on)
  }
})

// In the middle of a setup the list's + shows that, as any load of the
// chooser does, and still goes on to no CYFR.
test("the list's + during a setup shows its progress, and opens nothing by itself", async () => {
  const done = {setup: {run: 1, folder: "/home/ada/cyfr", steps: ["files", "settings", "images", "start"], done: true, seq: 6}}
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr", ...running(["files"], 2), cyfr: HOME, resume: HOME}, OPEN, APP + "&way=add",
    {setup: {"/bootstrap/setup": [done]}})
  assert.deepEqual([$("choose").hidden, $("setup").hidden], [true, false])
  await settled()
  assert.deepEqual([went.asked.map(([p]) => p), $("go").hidden], [["/bootstrap/setup"], false])
})

test("a paste into Connect while a Connect is in flight leaves the address it is connecting to", async () => {
  const {$, went} = await chooser("", {cyfr: HOME}, {error: "It did not answer."})
  $("connect").fire("submit")
  assert.equal($("connecting").disabled, true, "held while the Connect asks")
  $("address").paste("https://bob.example:8443", {disabled: $("connecting").disabled})
  assert.equal($("address").value, HOME)
  await settled()
  assert.deepEqual(went.asked, [["/bootstrap/connect", {address: HOME}]])
})

// Set up is the Connect page's own: no address of main's opens it.
test("set up opens from the Connect page's own button, and no address of main's opens it", async () => {
  const named = await chooser("", {}, OPEN, APP + "&way=setup", {docker: [{docker: {ready: true}}]})
  assert.deepEqual([named.$("choose").hidden, named.$("setup").hidden, named.went.asked], [false, true, []], "way=setup is none of main's")
  const {$, went} = await chooser("", {}, OPEN, APP, {docker: [{docker: {ready: true}}]})
  $("here").fire("click")
  await settled()
  assert.deepEqual([$("choose").hidden, $("setup").hidden], [true, false])
  assert.deepEqual(went.asked, [["/bootstrap/docker", {}]])
})

test("with no CYFR open a notice shows on Connect, and a Connect the person makes goes on", async () => {
  for (const [hash, on] of [[APP, []], [BOX, ["/"]]]) {
    const {$, went} = await chooser("", {}, OPEN, hash + "&notice=unleft")
    assert.deepEqual([$("choose").hidden, $("road").hidden], [false, true], hash)
    assert.equal($("notice").textContent, UNLEFT)
    assert.deepEqual(went.byItself, [], hash)
    $("connect").fire("submit")
    await settled()
    assert.deepEqual(went.byItself, on, hash)
  }
})

test("an answer to a Connect that names its CYFR beside an error says the error on the form and goes nowhere", async () => {
  const UNPREPARED = "The app did not get ready to open " + HOME + ". Connect again."
  for (const hash of [APP, BOX]) {
    const {$, went} = await chooser("", {cyfr: HOME}, {cyfr: HOME, error: UNPREPARED}, hash)
    $("connect").fire("submit")
    await settled()
    assert.equal($("notice").textContent, UNPREPARED, hash)
    assert.deepEqual([$("choose").hidden, $("road").hidden], [false, true], "Connect again")
    assert.deepEqual([went.byItself, went.pressed], [[], []], hash)
  }
})

test("an answer that is an error says the error and goes nowhere", async () => {
  const {$, went} = await chooser("unleft", {error: "The record could not be read."})
  assert.equal($("notice").textContent, "The record could not be read.")
  assert.deepEqual(went.byItself, [])
})

// ---- what the chooser says on main's behalf is main's alone to decide ----

const LOOPBACK = "http://127.0.0.1:7340"
const CHOOSER = LOOPBACK + "/bootstrap/"
const at = (url, showing, over = {}) => ({type: "navigate", window: "content", url, target: "top", asker: "top", showing, by: showing, ...over})
const ready = {type: "ready", url: CHOOSER + "#token=t", message: {type: "ready", url: CHOOSER + "#token=t", rail: LOOPBACK + "/rail/#read=r",
  update: LOOPBACK + "/update/#read=r"}}
const BOX_PROJECT = "/home/ana/cyfr"
// A CYFR opened in the app, where cyfr names the page main loads, and on the
// box's screen, where it names none.
const opens = (home, {proxy, url = home + "/auth/device/complete#dGlja2V0"} = {}) => [ready,
  {type: "home", message: {type: "home", home, attempt: 1, ...(proxy ? {proxy} : {})}},
  {type: "opened", home, ...(url ? {url} : {}), message: {type: "opened", home, attempt: 1, ...(url ? {url} : {})}}]
const open = opens(HOME)
const boxOpen = opens(HOME, {url: ""})
// A CYFR reached by its link, open: its proxy is the engine's route to it.
const LINKED = "http://h-xeypbemm44chehc5.localhost:4000"
const linkedOpen = opens(LINKED, {proxy: "socks5://127.0.0.1:41234"})

// Every notice, by name: its words, and what main observed that makes it
// load the chooser with it, after a CYFR opened (preface), in the app or on
// the box's screen (screen). A CYFR its words name is the one main observed
// it of (of), whichever the list selected last.
const NOTICES = {
  unleft: {words: UNLEFT, preface: open, observed: [{type: "navigate", window: "rail", url: LOOPBACK + "/rail/select?cyfr=https%3A%2F%2Fbob.example",
    target: "top", asker: "top", showing: LOOPBACK + "/rail/", by: LOOPBACK + "/rail/"}, {type: "late", id: 1}, ready]},
  unanswered: {of: HOME, words: UNANSWERED, screen: BOX_PROJECT, preface: boxOpen, observed: [{type: "load-failed", code: -106, url: HOME + "/threads"}]},
  unrouted: {of: LINKED, words: `The app could not open its way to the CYFR at ${LINKED}, so it loaded nothing from it. Connect again.`, preface: linkedOpen,
    observed: [{type: "unrouted"}, {type: "parted", id: 1}, {type: "left", message: {type: "left", id: 1}}]}
}

// Every way a load of the chooser can begin that is not main's, as main is
// asked about it.
const PAGES_WAYS = {
  "a navigation of the CYFR's page": (url) => at(url, HOME + "/threads"),
  "a navigation of the device's pages": (url) => at(url, LOOPBACK + "/"),
  "a navigation of the chooser's own page": (url) => at(url, CHOOSER),
  "a navigation no frame began": (url) => at(url, HOME + "/threads", {asker: "none", by: ""}),
  "a redirect of the CYFR's": (url) => at(url, HOME + "/threads", {redirect: true}),
  "a redirect of main's own load": (url) => at(url, CHOOSER, {redirect: true, asker: "none", by: ""}),
  "a frame's own": (url) => at(url, HOME + "/threads", {target: "frame", asker: "frame-inside", by: ""}),
  "the page's, of a frame": (url) => at(url, HOME + "/threads", {target: "frame"}),
  "a frame's, of the page": (url) => at(url, HOME + "/threads", {asker: "frame-inside", by: ""}),
  "a frame's redirect": (url) => at(url, HOME + "/threads", {target: "frame", redirect: true}),
  "a new window": (url) => ({type: "open-window", url}),
  "a confirmation window's navigation": (url) => at(url, LOOPBACK + "/confirm?ref=c", {window: "child"}),
  "a confirmation window's redirect": (url) => at(url, LOOPBACK + "/confirm?ref=c", {window: "child", redirect: true}),
  "a confirmation window's frame": (url) => at(url, LOOPBACK + "/confirm?ref=c", {window: "child", target: "frame"}),
  "the passkey page's navigation": (url) => ({type: "account-navigate", url, target: "top"})
}

// The chooser's address as a page could write it, in each spelling cyfr
// reads as the chooser's, with main's words: no page reaches one.
const written = (notice) => [CHOOSER, CHOOSER + "?x=1", LOOPBACK + "/%62ootstrap/", LOOPBACK + "/%2Fbootstrap/../bootstrap/",
  LOOPBACK + "/bootstrap%2F", LOOPBACK + "/x/../bootstrap/", "http://2130706433:7340/bootstrap/"]
  .map((base) => `${base}#on=app&notice=${notice}`)

test("every notice the chooser has is in this table", () => {
  const all = vm.runInNewContext(`(${/const notices=(\{[^;]*\});/.exec(script)[1]})`)
  assert.deepEqual(Object.keys(NOTICES).sort(), Object.keys(all).sort())
})

test("every notice against every way a load of the chooser can begin: main's alone shows it", async () => {
  for (const [notice, {words, of = "", observed, preface, screen = ""}] of Object.entries(NOTICES)) {
    let s = initial(screen)
    const effects = []
    for (const e of [...preface, ...observed]) {
      const r = step(s, e)
      s = r.state
      effects.push(...r.do)
    }
    const load = effects.filter((e) => e.chooser || e.back).at(-1)
    const told = load.chooser ?? load.back
    assert.deepEqual([...told], [of ? `${notice} ${of}` : notice], "main loads the chooser with it for what it observed")
    const mains = await chooser("", OPEN, OPEN, `${screen ? BOX : APP}&notice=${encodeURIComponent(told.join(","))}`)
    assert.equal(mains.$("notice").textContent, words, `${notice}: main's load`)
    assert.equal(mains.$("address").value, of || HOME, `${notice}: Connect again is at the CYFR it names`)

    for (const [where, opened] of [["", open], [BOX_PROJECT, boxOpen]]) {
      let o = initial(where)
      for (const e of opened) o = step(o, e).state
      assert.equal(o.name, "open")
      for (const state of [o, {...o, notices: [notice]}, step(initial(where), ready).state]) {
        for (const [way, event] of Object.entries(PAGES_WAYS)) {
          for (const url of written(notice)) {
            const r = step(state, event(url))
            assert.ok(r.open === "deny" || r.allow === false, `${notice}: ${way} to ${url} is refused`)
            assert.deepEqual(r.do.filter((e) => e.chooser || e.back || e.page || e.signin), [], `${notice}: ${way} has main load nothing`)
          }
        }
      }
    }

    // A document of the chooser that main's load did not make, which the
    // history can bring, says nothing on main's behalf, whatever its
    // address says.
    const saved = mains.went.entry
    for (const fragment of ["", `#notice=${notice}`]) {
      for (const [type, entry] of [["navigate", null], ["navigate", saved], ["back_forward", saved], ["reload", null]]) {
        const {$} = await chooser("", OPEN, OPEN, fragment, {type, saved: entry})
        assert.ok(!$("notice").textContent.includes(words), `${notice}: ${type}, ${fragment}`)
      }
    }
    const back = await chooser("", OPEN, OPEN, "", {type: "back_forward", saved})
    assert.equal((await reload(back.went)).$("notice").textContent, "", `${notice}: a reload after the history brought it back`)
    assert.equal((await reload(mains.went)).$("notice").textContent, words, `${notice}: main's load, reloaded`)
  }
})

// Setting up CYFR on this computer: in CYFR's one folder, cyfr's word,
// and no other.
test("the setup screen names the folder cyfr answers, offers no other, and no request names one", async () => {
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr"}, OPEN, APP, {docker: [{docker: {ready: true}}]})
  $("here").fire("click")
  await settled()
  assert.equal($("setup").hidden, false)
  assert.equal($("folder").textContent, "/home/ada/cyfr")
  assert.equal($("change"), undefined, "no Change…")
  assert.ok(!/Change|pick/.test(page), "the page offers no other folder")
  for (const [, body] of went.asked) assert.ok(!JSON.stringify(body).includes("/home/ada"), JSON.stringify(body))
})

// The Docker check: shown once the person chose to set up here, asked of
// cyfr at that press and at each Check again, its commands text to copy
// and its page a link.
test("Set up CYFR on this computer shows its screen and asks whether Docker answers; Check again asks again", async () => {
  const docker = [{docker: {sentence: "Docker does not answer this account", commands: ["sudo apt-get update", "sudo usermod -aG docker ada"]}},
    {docker: {ready: true}}]
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr"}, {}, APP, {docker})
  assert.deepEqual([$("choose").hidden, $("setup").hidden], [false, true], "the first screen offers it")
  assert.deepEqual(went.asked, [], "nothing asks Docker before the press")
  $("here").fire("click")
  assert.deepEqual([$("choose").hidden, $("setup").hidden], [true, false])
  assert.equal($("docker").textContent, "Checking whether Docker answers\u2026")
  await settled()
  assert.deepEqual(went.asked, [["/bootstrap/docker", {}]])
  assert.equal($("docker").textContent, "Docker does not answer this account.")
  assert.deepEqual([$("run").hidden, $("commands").hidden, $("install").hidden, $("recheck").hidden], [false, false, true, false])
  assert.equal($("start").hidden, true, "no Set up and start while Docker does not answer")
  assert.equal($("commands").textContent, "sudo apt-get update\nsudo usermod -aG docker ada", "text to copy")
  $("recheck").fire("click")
  await settled()
  assert.equal(went.asked.length, 2, "Check again asks again")
  assert.equal($("docker").textContent, "Docker answers on this computer.")
  assert.deepEqual([$("run").hidden, $("commands").hidden, $("install").hidden, $("recheck").hidden], [true, true, true, true])
  assert.equal($("start").hidden, false, "Set up and start once it does")
  assert.deepEqual(went.pressed, [], "the app goes nowhere and runs nothing")
  $("back").fire("click")
  assert.deepEqual([$("choose").hidden, $("setup").hidden], [false, true])
})

// The AppArmor profile this computer lacks: its sentence and its command,
// in Docker's list, before Set up and start can be pressed.
const PROFILE = "CYFR's AppArmor profile, the rules that limit what the programs CYFR runs can reach, is not loaded on this computer"
const LOAD = "cyfr apparmor-profile | sudo sh -c 'cat > /etc/apparmor.d/cyfr-locus-1'"

test("a profile this computer lacks is named with what Docker needs, one Copy for the list, and Check again looks at both", async () => {
  const docker = [{docker: {sentence: "Docker is not installed here", profile: PROFILE, commands: ["sudo apt-get update", LOAD]}},
    {docker: {ready: true, profile: PROFILE, commands: [LOAD]}}, {docker: {ready: true}}]
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr"}, {}, APP, {docker})
  $("here").fire("click")
  assert.equal($("profile").hidden, true, "nothing of it while checking")
  await settled()
  assert.deepEqual([$("docker").textContent, $("profile").textContent, $("profile").hidden], ["Docker is not installed here.", PROFILE + ".", false])
  assert.equal($("commands").textContent, "sudo apt-get update\n" + LOAD)
  $("copyrun").fire("click")
  await settled()
  assert.deepEqual([went.copied, $("copiedrun").textContent], [["sudo apt-get update\n" + LOAD], "Copied."])
  $("recheck").fire("click")
  await settled()
  assert.deepEqual([$("docker").textContent, $("profile").hidden, $("commands").textContent], ["Docker answers on this computer.", false, LOAD])
  assert.equal($("copiedrun").textContent, "", "what was copied is another list")
  assert.deepEqual([$("start").hidden, $("recheck").hidden], [true, false], "no Set up and start without the profile")
  $("recheck").fire("click")
  await settled()
  assert.deepEqual([$("profile").hidden, $("run").hidden, $("recheck").hidden, $("start").hidden], [true, true, true, false])
})

test("commands that cannot be copied say so", async () => {
  const {$} = await chooser("", {folder: "/home/ada/cyfr"}, {}, APP, {copy: false, docker: [{docker: {sentence: "x", commands: ["sudo y"]}}]})
  $("here").fire("click")
  await settled()
  $("copyrun").fire("click")
  await settled()
  assert.equal($("copiedrun").textContent, "The commands could not be copied: select them and copy them.")
})

test("a setup stopped by a profile gone since the check keeps its sentence over the same list as at first, with Copy and Check again", async () => {
  const failed = {setup: {folder: "/home/ada/cyfr", steps: ["files"], error: "Locus runs under the AppArmor profile", seq: 2}}
  const setup = {"/bootstrap/start": [running([], 1)], "/bootstrap/setup": [failed]}
  const {$} = await chooser("", {folder: "/home/ada/cyfr"}, {}, APP,
    {docker: [{docker: {ready: true}}, {docker: {ready: true, profile: PROFILE, commands: [LOAD]}}, {docker: {ready: true}}], setup})
  $("here").fire("click")
  await settled()
  $("start").fire("click")
  await settled()
  await settled()
  assert.equal($("notice").textContent, "Locus runs under the AppArmor profile.", "why it stopped stays")
  assert.deepEqual([$("profile").hidden, $("commands").textContent, $("run").hidden], [false, LOAD, false])
  assert.deepEqual([$("recheck").hidden, $("start").hidden, $("progress").hidden], [false, true, true])
  $("recheck").fire("click")
  await settled()
  assert.deepEqual([$("run").hidden, $("recheck").hidden, $("start").hidden, $("notice").textContent], [true, true, false, ""])
})

test("where Docker is to be installed from its page, the chooser links to it; a Docker elsewhere or a login missing is its sentence alone", async () => {
  const page = "https://www.docker.com/products/docker-desktop/"
  const docker = [{docker: {sentence: "Docker did not say where it runs containers", page}},
    {docker: {sentence: "Docker does not answer this account until you log out and in again"}},
    {error: "CYFR locked. Connect again."}]
  const {$} = await chooser("", {folder: "/home/ada/cyfr"}, {}, APP, {docker})
  $("here").fire("click")
  await settled()
  assert.equal($("page").href, page)
  assert.deepEqual([$("install").hidden, $("commands").hidden], [false, true])
  $("recheck").fire("click")
  await settled()
  assert.equal($("docker").textContent, "Docker does not answer this account until you log out and in again.")
  assert.deepEqual([$("install").hidden, $("commands").hidden, $("recheck").hidden], [true, true, false])
  $("recheck").fire("click")
  await settled()
  assert.equal($("docker").textContent, "CYFR locked. Connect again.")
})

// Set up and start: offered once Docker answers, its progress shown step
// by step, then the first person's page; its failure in its sentence with
// Try again; and after a lock, its progress again with nothing opened by
// itself.
const SETUP_WORDS = ["Getting CYFR's files", "Writing its settings", "Downloading CYFR", "Starting CYFR"]
const running = (steps, seq) => ({setup: {run: 1, folder: "/home/ada/cyfr", steps, seq}})
const progressOf = ($) => $("progress").textContent.split("\n")

test("Set up and start shows its steps as they begin, then opens the CYFR set up as Connect does", async () => {
  const setup = {
    "/bootstrap/start": [running([], 1)],
    "/bootstrap/setup": [running(["files"], 2), running(["files", "settings", "images", "start"], 5),
      {setup: {run: 1, folder: "/home/ada/cyfr", steps: ["files", "settings", "images", "start"], done: true, seq: 6}}],
    "/bootstrap/open": [{cyfr: "http://h-xeypbemm44chehc5.localhost:4000", next: "/"}]
  }
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr"}, {}, APP, {docker: [{docker: {ready: true}}], setup})
  $("here").fire("click")
  await settled()
  assert.equal($("start").hidden, false, "offered once Docker answers")
  $("start").fire("click")
  await settled()
  assert.deepEqual(went.asked.map(([p]) => p), ["/bootstrap/docker", "/bootstrap/start", "/bootstrap/setup", "/bootstrap/setup",
    "/bootstrap/setup", "/bootstrap/open"])
  assert.deepEqual(went.asked.filter(([p]) => p === "/bootstrap/setup").map(([, b]) => b), [{seen: 1}, {seen: 2}, {seen: 5}],
    "each wait is for the step after the one shown")
  assert.deepEqual(went.asked.find(([p]) => p === "/bootstrap/start")[1], {run: 0}, "the page names no folder: the setup it shows")
  assert.deepEqual(progressOf($), ["Setting up CYFR in /home/ada/cyfr", ...SETUP_WORDS])
  assert.equal($("notice").textContent, "Opening CYFR\u2026")
  assert.deepEqual([went.byItself, went.pressed], [[], []], "then it is main's to show")
})

// On macOS the setup first links the app's cyfr for Terminal, saying so
// before macOS's own dialog asks: linked, the CYFR opens as ever; refused,
// the page says cyfr is not in Terminal and how to link it, and opens
// nothing by itself, so the sentence is there to read, with Open CYFR.
test("Set up and start on macOS says it links cyfr for Terminal, and where it did not, says so and waits for Open CYFR", async () => {
  const LINKING = "Linking cyfr as /usr/local/bin/cyfr, so cyfr up, cyfr down and the rest work in Terminal: macOS asks for your password"
  const NOT_LINKED = "cyfr is not in Terminal. To link it, run there: sudo mkdir -p /usr/local/bin && sudo ln -s /Applications/CYFR.app/Contents/Resources/cyfr /usr/local/bin/cyfr"
  for (const [steps, opened] of [[["terminal"], true], [["terminal", "noterminal"], false]]) {
    const all = [...steps, "files", "settings", "images", "start"]
    const setup = {
      "/bootstrap/start": [running([], 1)],
      "/bootstrap/setup": [running(steps, 2), {setup: {run: 1, folder: "/home/ada/cyfr", steps: all, done: true, seq: 7}}],
      "/bootstrap/open": [{cyfr: "http://h-xeypbemm44chehc5.localhost:4000", next: "/"}]
    }
    const {$, went} = await chooser("", {folder: "/home/ada/cyfr"}, {}, APP, {docker: [{docker: {ready: true}}], setup})
    $("here").fire("click")
    await settled()
    $("start").fire("click")
    await settled()
    const said = ["Setting up CYFR in /home/ada/cyfr", LINKING, ...(steps.length > 1 ? [NOT_LINKED] : []), ...SETUP_WORDS]
    assert.deepEqual(progressOf($), said, steps.join())
    assert.equal(went.asked.some(([p]) => p === "/bootstrap/open"), opened, steps.join())
    assert.equal($("go").hidden, opened, "Open CYFR is offered where nothing opened")
    assert.deepEqual(went.byItself, [], steps.join())
  }
})

// A setup that failed: its sentence stays, and the page is as at first.
async function failedSetup(after, ...more) {
  const setup = {"/bootstrap/start": [running([], 1), running([], 3)], "/bootstrap/setup": [
    {setup: {folder: "/home/ada/cyfr", steps: ["files"], error: "CYFR's files could not be downloaded", seq: 2}}, running(["files"], 4),
    {error: "CYFR locked. Connect again."}]}
  const page = await chooser("", {folder: "/home/ada/cyfr"}, {}, APP, {docker: [{docker: {ready: true}}, after, ...more], setup})
  page.$("here").fire("click")
  await settled()
  page.$("start").fire("click")
  await settled()
  return page
}

test("a setup that failed says why and checks again as at first: nothing offered until the check answers, then Set up and start", async () => {
  const held = Promise.withResolvers()
  const {$, went} = await failedSetup(held.promise)
  assert.deepEqual([$("notice").textContent, $("notice").className], ["CYFR's files could not be downloaded.", "bad"])
  assert.equal($("docker").textContent, "Checking whether Docker answers\u2026")
  assert.deepEqual([$("start").hidden, $("recheck").hidden, $("progress").hidden, $("go").hidden, $("back").hidden], [true, true, true, true, false])
  held.resolve({docker: {ready: true}})
  await settled()
  assert.equal($("notice").textContent, "CYFR's files could not be downloaded.", "why stays")
  assert.deepEqual([$("start").hidden, $("recheck").hidden], [false, true])
  $("start").fire("click")
  await settled()
  assert.equal(went.asked.filter(([p]) => p === "/bootstrap/start").length, 2)
  assert.deepEqual(went.byItself, [], "nothing opened")
})

test("a check that fails after a failed setup says so with Check again", async () => {
  const {$} = await failedSetup({error: "The app's connection stopped. Quit it and open it again."})
  assert.equal($("docker").textContent, "The app's connection stopped. Quit it and open it again.")
  assert.deepEqual([$("notice").textContent, $("recheck").hidden, $("start").hidden], ["CYFR's files could not be downloaded.", false, true])
})

test("leaving a failed setup takes its sentence and its check along; coming back starts as at first", async () => {
  const late = Promise.withResolvers()
  const {$} = await failedSetup(late.promise, {docker: {sentence: "Docker is not installed here"}})
  $("back").fire("click")
  assert.deepEqual([$("notice").textContent, $("setup").hidden, $("choose").hidden], ["", true, false])
  $("here").fire("click")
  await settled()
  late.resolve({docker: {ready: true}})
  await settled()
  assert.equal($("notice").textContent, "")
  assert.equal($("docker").textContent, "Docker is not installed here.", "the check left behind draws nothing")
  assert.deepEqual([$("recheck").hidden, $("start").hidden], [false, true])
})

test("after a lock the chooser shows the setup's progress again, and once it is done opens nothing by itself", async () => {
  const done = {setup: {run: 1, folder: "/home/ada/cyfr", steps: ["files", "settings", "images", "start"], done: true, seq: 6}}
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr", ...running(["files", "settings"], 3), resume: HOME}, {}, APP,
    {setup: {"/bootstrap/setup": [done], "/bootstrap/open": [{cyfr: "http://h-xeypbemm44chehc5.localhost:4000", next: "/"}]}})
  assert.deepEqual([$("choose").hidden, $("setup").hidden], [true, false])
  await settled()
  assert.deepEqual(progressOf($), ["Setting up CYFR in /home/ada/cyfr", ...SETUP_WORDS])
  assert.equal($("notice").textContent, "CYFR is set up in /home/ada/cyfr and started.")
  assert.equal($("go").hidden, false, "Open CYFR is offered")
  assert.deepEqual(went.asked.map(([p]) => p), ["/bootstrap/setup"], "nothing opened or connected by itself")
  assert.deepEqual(went.byItself, [])
  $("go").fire("click")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/open", {run: 1}], "Open CYFR is the press, for the setup shown")
})

test("the CYFR set up opens through main, and every request says the time its page was shown in", async () => {
  const done = {setup: {run: 1, folder: "/home/ada/cyfr", steps: ["files", "settings", "images", "start"], done: true, seq: 2}}
  const setup = {"/bootstrap/start": [running([], 1)], "/bootstrap/setup": [done], "/bootstrap/open": [{cyfr: "http://h-xeypbemm44chehc5.localhost:4000", next: "/"}]}
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr", epoch: 4}, {}, APP, {docker: [{docker: {ready: true}}], setup})
  $("here").fire("click")
  await settled()
  $("start").fire("click")
  await settled()
  assert.deepEqual(went.asked.find(([p]) => p === "/bootstrap/start")[1], {run: 0})
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/open", {run: 1}])
  assert.deepEqual(went.byItself, [], "main loads its page")
  assert.deepEqual(went.epochs, [0, 4, 4, 4, 4], "the state asked first, then each request in the time it answered")
})

test("a refused Open of the CYFR set up says why", async () => {
  const done = {folder: "/home/ada/cyfr", setup: {run: 1, folder: "/home/ada/cyfr", steps: [], done: true, seq: 2}}
  for (const [answered, words] of [[{error: "CYFR locked. Connect again."}, "CYFR locked. Connect again."], [{}, "CYFR did not open."]]) {
    const {$, went} = await chooser("", done, {}, APP, {setup: {"/bootstrap/open": [answered]}})
    $("go").fire("click")
    await settled()
    assert.equal($("notice").textContent, words)
    assert.equal($("go").hidden, false, "Open CYFR is offered again")
    assert.deepEqual(went.byItself, [])
  }
})

test("a folder set up already offers Open CYFR on the setup screen, and none is offered for one that is not or while a setup runs", async () => {
  for (const [state, offered] of [[{folder: "/home/ada/cyfr", found: true}, true], [{folder: "/home/ada/cyfr"}, false],
    [{folder: "/home/ada/cyfr", found: true, ...running(["files"], 2)}, false]]) {
    const {$, went} = await chooser("", state, {}, APP, {docker: [{docker: {ready: true}}],
      setup: {"/bootstrap/setup": [new Promise(() => {})], "/bootstrap/open": [{cyfr: "http://h-xeypbemm44chehc5.localhost:4000", next: "/"}]}})
    $("here").fire("click")
    await settled()
    assert.equal($("go").hidden, !offered, JSON.stringify(state))
    if (!offered) continue
    $("go").fire("click")
    await settled()
    assert.deepEqual(went.asked.at(-1), ["/bootstrap/open", {run: 0}])
    assert.deepEqual([$("notice").textContent, $("go").hidden, went.byItself], ["Opening CYFR\u2026", true, []], "and main shows it")
  }
})

// A setup done before the chooser loaded says nothing of now: its CYFR may
// have stopped since. The rail's Set up shows the setup screen as it is,
// with Set up and start, which sets up again for that run, Open CYFR and
// Connect instead; the rail's CYFR connects to it.
test("a chooser loaded after a setup done shows the ways on, Set up and start among them, and claims nothing started", async () => {
  const done = {setup: {run: 1, folder: "/home/ada/cyfr", steps: ["files", "settings", "images", "start"], done: true, seq: 6}}
  const state = {folder: "/home/ada/cyfr", found: true, ...done}
  const {$, went} = await chooser("", state, {}, APP, {docker: [{docker: {ready: true}}],
    setup: {"/bootstrap/start": [running([], 7)], "/bootstrap/setup": [new Promise(() => {})]}})
  $("here").fire("click")
  await settled()
  assert.equal($("notice").textContent, "", "nothing said of the setup done")
  assert.deepEqual([$("setup").hidden, $("progress").hidden, $("start").hidden, $("go").hidden, $("back").hidden],
    [false, true, false, false, false], "the setup screen with Set up and start, Open CYFR and Connect instead")
  $("start").fire("click")
  await settled()
  assert.deepEqual(went.asked.find(([p]) => p === "/bootstrap/start")[1], {run: 1}, "for the setup done")
  assert.deepEqual(progressOf($), ["Setting up CYFR in /home/ada/cyfr\u2026"], "the new setup's own progress")
  const rail = await chooser("", state, {}, APP + "&connect=" + encodeURIComponent(HOME), {})
  assert.deepEqual(rail.went.asked, [["/bootstrap/connect", {address: HOME, kept: true}]], "the rail's CYFR is connected to")
  assert.equal(rail.$("setup").hidden, true)
})

// The notice of a page cyfr refuses: one main gives no run token.
const NOT_OWN = "This page is not the app's own. Quit the app and open it again."

test("the first read of the state, refused for want of the run token, is asked again, and the chooser shows its way on with no notice", async () => {
  const {$, went} = await chooser("", {cyfr: HOME}, OPEN, APP, {refused: {"/bootstrap/state": [403]}})
  assert.deepEqual([went.bodies.length, $("notice").textContent, $("address").value], [1, "", ""], "refused, it says nothing yet")
  assert.equal(await wait(went), 125)
  assert.equal(went.bodies.length, 2, "asked again")
  assert.equal($("notice").textContent, "")
  assert.deepEqual([$("choose").hidden, $("address").value], [false, HOME], "Connect, at the CYFR answered")
  assert.deepEqual(went.timers, [], "and nothing more is asked")
})

test("a page cyfr refuses every time says it is not the app's own once its asking is up, under two seconds, and not before", async () => {
  const {$, went} = await chooser("", OPEN, OPEN, APP, {refused: {"/bootstrap/state": Array(9).fill(403)}})
  const waited = []
  for (let ms; (ms = await wait(went)) !== null;) {
    waited.push(ms)
    if (went.timers.length) assert.equal($("notice").textContent, "", `nothing said after ${waited.join("+")} ms`)
  }
  assert.deepEqual(waited, [125, 250, 500, 1000])
  assert.ok(waited.reduce((a, b) => a + b) < 2000)
  assert.equal(went.bodies.length, 5, "the state read five times")
  assert.equal($("notice").textContent, NOT_OWN)
  assert.deepEqual([$("choose").hidden, $("road").hidden], [false, true], "and no way on")
})

test("nothing else is asked again: the first read refused otherwise, and a refused press, say so at once", async () => {
  for (const status of [503, 421, 400]) {
    const {$, went} = await chooser("", OPEN, OPEN, APP, {refused: {"/bootstrap/state": [status]}})
    assert.deepEqual([went.bodies.length, went.timers, $("notice").textContent], [1, [], NOT_OWN], String(status))
  }
  const {$, went} = await chooser("", {cyfr: HOME}, OPEN, APP, {refused: {"/bootstrap/connect": [403]}})
  $("connect").fire("submit")
  await settled()
  assert.deepEqual([went.asked.length, went.timers, went.pressed, $("notice").textContent], [1, [], [], NOT_OWN], "a press")
})

// Ways in, for the CYFR set up in the folder shown: how it is reached and
// the kinds it may take, as cyfr's answer names them; the change to the
// kind pressed, with the options that kind takes, shown before it is made;
// and a refusal of the change in the engine's own words.
test("Ways in shows how the folder's CYFR is reached, shows the change pressed, and says a refusal in the engine's words", async () => {
  const kinds = [{kind: "none", who: "only this computer"}, {kind: "domain", who: "anyone on the internet, who still has to sign in", options: ["domain", "acme-email"]}]
  const now = {kind: "none", private: "http://h-xeypbemm44chehc5.localhost:4000", kinds}
  const preview = ["CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine.", "  Certificate email: none → ops@example.com"]
  const refused = "How CYFR is reached changed after the change was shown to you (it is now: Who can reach CYFR: only this computer). Nothing was changed. Run the command again to review the change."
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr", found: true}, {}, APP, {docker: [{docker: {ready: true}}],
    setup: {"/bootstrap/ways": [{folder: "/home/ada/cyfr", ways: now}],
      "/bootstrap/preview": [{ways: {...now, preview}, shown: 7}],
      "/bootstrap/change": [{ways: {...now, error: refused}}]}})
  $("here").fire("click")
  await settled()
  assert.equal($("wayin").hidden, false)
  $("wayin").fire("click")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/ways", {}])
  assert.equal($("reach").hidden, false)
  assert.equal($("setup").hidden, true)
  assert.deepEqual([$("where").textContent, $("private").textContent, $("browser").textContent, $("kind").textContent],
    ["/home/ada/cyfr", now.private, "None", "none"])
  // The kinds are the answer's, each with who reaches CYFR so, the kind now
  // chosen.
  const offered = $("kinds").children.map((l) => l.children.map((c) => c.textContent || c.value))
  assert.deepEqual(offered, [["none", "none", "only this computer"], ["domain", "domain", "anyone on the internet, who still has to sign in"]])
  const [none, domain] = $("kinds").children.map((l) => l.children[0])
  assert.deepEqual([none.checked, domain.checked], [true, false])
  assert.deepEqual([$("fordomain").hidden, $("foracmeemail").hidden, $("forpublish").hidden], [true, true, true])

  none.checked = false
  domain.checked = true
  $("way").fire("input")
  assert.deepEqual([$("fordomain").hidden, $("foracmeemail").hidden, $("forpublish").hidden], [false, false, true])
  $("domain").value = " cyfr.example.com "
  $("acmeemail").value = "ops@example.com"
  $("way").fire("submit")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/preview", {way: {kind: "domain", domain: "cyfr.example.com", acme_email: "ops@example.com"}}])
  assert.equal($("shown").textContent, preview.join("\n"))
  assert.deepEqual([$("shown").hidden, $("make").hidden, $("keep").hidden, $("show").hidden], [false, false, false, true])

  $("make").fire("click")
  await settled()
  // cyfr keeps the change it showed: the page names its number alone.
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/change", {shown: 7}])
  assert.equal($("notice").textContent, refused)
  assert.equal($("make").hidden, true)
  assert.equal($("leave").hidden, false)
  // Refused, nothing changed: the change can be shown again.
  assert.equal($("show").hidden, false)
})

// The link for the CYFR app on Ways in: shown as cyfr answers it, its line,
// its text and its QR code drawn from the modules alone, or why there is
// none; its switch shows the change of the link alone and makes it by the
// number shown, as a browser address's change is, ending on the link as
// the change read it, and a refused change keeps what the last look read.
test("Ways in shows the link with its QR code, and its switch turns it off as a change shown first", async () => {
  const kinds = [{kind: "none", who: "only this computer"}]
  const line = "In the CYFR app, under Connect to CYFR Server, scan this code or paste the link:"
  const on = {state: "on", line, text: "cyfr://link/1/4000/abc", size: 25, path: "M4 4h1v1h-1z"}
  const now = {kind: "none", private: "http://h-xeypbemm44chehc5.localhost:4000", kinds, link: on}
  const preview = ["CYFR will be reached from this computer.", "  Link for the CYFR app: on → off"]
  const refused = "Docker here runs containers on another computer, so CYFR cannot be set up on this one with it. Nothing was written"
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr", found: true}, {}, APP, {docker: [{docker: {ready: true}}],
    setup: {"/bootstrap/ways": [{ways: now}],
      "/bootstrap/preview": [{ways: {...now, link: undefined, preview}, shown: 4}, {ways: {...now, link: undefined, preview: ["  Link for the CYFR app: off → on"]}, shown: 5}],
      "/bootstrap/change": [{ways: {...now, said: ["The CYFR app no longer reaches this server through its link."], link: {state: "off"}}}, {ways: {...now, link: {state: "off"}, error: refused}}]}})
  $("here").fire("click")
  await settled()
  $("wayin").fire("click")
  await settled()
  assert.deepEqual([$("linkis").textContent, $("linkline").textContent, $("linktext").textContent], ["on", line, on.text])
  assert.deepEqual([$("linkline").hidden, $("linktext").hidden, $("linkqr").hidden, $("linkwhy").hidden, $("linkswitch").hidden], [false, false, false, true, false])
  const [svg] = $("linkqr").children
  assert.deepEqual([svg.attributes.viewBox, svg.children[1].attributes.d], ["0 0 25 25", on.path])
  assert.equal($("linkswitch").textContent, "Turn the link off")

  $("linkswitch").fire("click")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/preview", {way: {link: "off"}}])
  assert.equal($("shown").textContent, preview.join("\n"))
  assert.deepEqual([$("make").hidden, $("keep").hidden], [false, false])
  $("make").fire("click")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/change", {shown: 4}])
  assert.equal($("shown").textContent, "The CYFR app no longer reaches this server through its link.")
  assert.deepEqual([$("linkis").textContent, $("linkline").hidden, $("linktext").hidden, $("linkqr").hidden], ["off", true, true, true])
  assert.equal($("linkswitch").textContent, "Turn the link on")

  // Turning it on again is refused with nothing moved: the link is as the
  // refusal says, off.
  $("linkswitch").fire("click")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/preview", {way: {link: "on"}}])
  $("make").fire("click")
  await settled()
  assert.equal($("notice").textContent, refused)
  assert.deepEqual([$("linkis").textContent, $("linkswitch").textContent], ["off", "Turn the link on"])
})

// A change of the link refused because the link moved since the preview
// (turned off at a terminal) says the link as it is now: off, its text and
// QR code gone, and the switch turns it on.
test("Ways in says the link as a refused change finds it, when the link moved since the preview", async () => {
  const kinds = [{kind: "none", who: "only this computer"}]
  const on = {state: "on", line: "In the CYFR app, under Connect to CYFR Server, scan this code or paste the link:", text: "cyfr://link/1/4000/abc", size: 25, path: "M4 4h1v1h-1z"}
  const now = {kind: "none", private: "http://h-xeypbemm44chehc5.localhost:4000", kinds, link: on}
  const refused = "The link for the CYFR app is off already. Nothing was changed."
  const {$} = await chooser("", {folder: "/home/ada/cyfr", found: true}, {}, APP, {docker: [{docker: {ready: true}}],
    setup: {"/bootstrap/ways": [{ways: now}],
      "/bootstrap/preview": [{ways: {...now, link: undefined, preview: ["  Link for the CYFR app: on → off"]}, shown: 2}],
      "/bootstrap/change": [{ways: {...now, link: {state: "off"}, error: refused}}]}})
  $("here").fire("click")
  await settled()
  $("wayin").fire("click")
  await settled()
  $("linkswitch").fire("click")
  await settled()
  $("make").fire("click")
  await settled()
  assert.equal($("notice").textContent, refused)
  assert.deepEqual([$("linkis").textContent, $("linkline").hidden, $("linktext").hidden, $("linkqr").hidden, $("linkswitch").textContent],
    ["off", true, true, true, "Turn the link on"])
})

test("Ways in says why there is no link while it is on and the server holds none", async () => {
  const why = "The link is on, but not connected yet (the link service has not given the server its link). Open Ways in again in a minute; Open CYFR starts CYFR if it is stopped."
  const now = {kind: "none", private: "http://h-xeypbemm44chehc5.localhost:4000", kinds: [{kind: "none", who: "only this computer"}], link: {state: "on", why}}
  const {$} = await chooser("", {folder: "/home/ada/cyfr", found: true}, {}, APP, {docker: [{docker: {ready: true}}],
    setup: {"/bootstrap/ways": [{ways: now}]}})
  $("here").fire("click")
  await settled()
  $("wayin").fire("click")
  await settled()
  assert.deepEqual([$("linkis").textContent, $("linkwhy").textContent, $("linkwhy").hidden], ["on", why, false])
  assert.deepEqual([$("linkline").hidden, $("linktext").hidden, $("linkqr").hidden, $("linkswitch").textContent], [true, true, true, "Turn the link off"])
})

// The form leaves every judgement of what was typed to the engine: no
// field of it is checked by the page or the engine's window, so a value a
// browser would refuse, in a field the kind chosen hides too, never holds
// a submit.
test("Ways in's form is checked by the engine alone", () => {
  assert.match(page, /<form id="way" novalidate>/)
  for (const [tag] of page.matchAll(/<input [^>]*>/g)) {
    if (!/id="(domain|acmeemail|publish)"/.test(tag)) continue
    assert.doesNotMatch(tag, /\b(type="email"|required|pattern=)/, tag)
  }
})

test("a preview answered after the form was edited is not shown, and nothing can be made of it", async () => {
  const kinds = [{kind: "none", who: "only this computer"}, {kind: "domain", who: "anyone on the internet, who still has to sign in", options: ["domain", "acme-email"]}]
  const now = {kind: "none", private: "http://h-xeypbemm44chehc5.localhost:4000", kinds}
  let answer
  const held = new Promise((resolve) => { answer = resolve })
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr", found: true}, {}, APP, {docker: [{docker: {ready: true}}],
    setup: {"/bootstrap/ways": [{ways: now}], "/bootstrap/preview": [held]}})
  $("here").fire("click")
  await settled()
  $("wayin").fire("click")
  await settled()
  const [none, domain] = $("kinds").children.map((l) => l.children[0])
  none.checked = false
  domain.checked = true
  $("way").fire("input")
  $("domain").value = "cyfr.example.com"
  $("way").fire("submit")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/preview", {way: {kind: "domain", domain: "cyfr.example.com", acme_email: ""}}])
  $("domain").value = "elsewhere.example.com"
  $("way").fire("input")
  answer({ways: {...now, preview: ["CYFR will be reached by anyone on the internet, who still has to sign in, at https://cyfr.example.com, through ports 80 and 443 on this machine."]}})
  await settled()
  await settled()
  assert.deepEqual([$("shown").hidden, $("make").hidden, $("show").hidden], [true, true, false])
  assert.equal($("notice").textContent, "")
})

test("a change whose outcome the app does not know says the engine's sentence and offers only Back", async () => {
  const kinds = [{kind: "none", who: "only this computer"}, {kind: "domain", who: "anyone on the internet, who still has to sign in", options: ["domain"]}]
  const now = {kind: "none", private: "http://h-xeypbemm44chehc5.localhost:4000", kinds, link: {state: "off"}}
  const unknown = "This command lost track of the change before it finished (setup's work ended before it finished (signal: killed)), so it may have been applied. Do not ask for it again: run `cyfr access --resume`, which finishes it under the lock and reports what happened."
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr", found: true}, {}, APP, {docker: [{docker: {ready: true}}],
    setup: {"/bootstrap/ways": [{ways: now}, {ways: now}], "/bootstrap/preview": [{ways: {...now, preview: ["CYFR will be reached from this computer."]}, shown: 3}],
      "/bootstrap/change": [{ways: {error: unknown}}]}})
  $("here").fire("click")
  await settled()
  $("wayin").fire("click")
  await settled()
  $("way").fire("submit")
  await settled()
  $("make").fire("click")
  await settled()
  assert.equal($("notice").textContent, unknown)
  assert.deepEqual([$("show").hidden, $("make").hidden, $("keep").hidden, $("leave").hidden, $("linkswitch").hidden], [true, true, true, false, true])
  // Until Back, the form takes no input: an edit or a kind chosen, and a
  // submit, change nothing on the page and ask nothing.
  assert.equal($("taking").disabled, true)
  const asked = went.asked.length
  const [none, domain] = $("kinds").children.map((l) => l.children[0])
  none.checked = false
  domain.checked = true
  $("way").fire("input")
  $("domain").value = "cyfr.example.com"
  $("way").fire("input")
  $("way").fire("submit")
  $("linkswitch").fire("click")
  await settled()
  assert.equal($("notice").textContent, unknown)
  assert.deepEqual([$("show").hidden, $("make").hidden, $("fordomain").hidden], [true, true, true])
  assert.equal(went.asked.length, asked)
  // Ways in again reads the state afresh, and takes input.
  $("leave").fire("click")
  $("wayin").fire("click")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/ways", {}])
  assert.deepEqual([$("taking").disabled, $("show").hidden], [false, false])
})


test("a change shown is made only as shown: an edit after it hides Make this change, and Keep it as it is changes nothing", async () => {
  const kinds = [{kind: "none", who: "only this computer"}, {kind: "proxy", who: "whoever your own proxy lets through, who still has to sign in", options: ["domain", "publish"]}]
  const now = {kind: "proxy", private: "http://h-xeypbemm44chehc5.localhost:4000", browser: "https://cyfr.example.com", kinds}
  const {$, went} = await chooser("", {folder: "/home/ada/cyfr", found: true}, {}, APP, {docker: [{docker: {ready: true}}],
    setup: {"/bootstrap/ways": [{ways: now}], "/bootstrap/preview": [1, 2].map((n) => ({ways: {...now, preview: ["CYFR will be reached from this computer at http://h-xeypbemm44chehc5.localhost:4000."]}, shown: n}))}})
  $("here").fire("click")
  await settled()
  $("wayin").fire("click")
  await settled()
  assert.deepEqual([$("browser").textContent, $("kind").textContent, $("fordomain").hidden, $("forpublish").hidden], ["https://cyfr.example.com", "proxy", false, false])
  const [none, proxy] = $("kinds").children.map((l) => l.children[0])
  none.checked = true
  proxy.checked = false
  $("way").fire("input")
  $("way").fire("submit")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/preview", {way: {kind: "none"}}])
  assert.equal($("make").hidden, false)
  $("way").fire("input")
  assert.deepEqual([$("make").hidden, $("shown").hidden, $("show").hidden], [true, true, false])
  $("way").fire("submit")
  await settled()
  $("keep").fire("click")
  assert.deepEqual([$("make").hidden, $("shown").hidden], [true, true])
  assert.equal($("notice").textContent, "Nothing changed.")
  assert.ok(!went.asked.some(([path]) => path === "/bootstrap/change"))
  $("leave").fire("click")
  assert.deepEqual([$("reach").hidden, $("setup").hidden], [true, false])
})

// A link's CYFR that has not let this computer in: the chooser shows the
// request cyfr answers with, its QR code drawn from the modules alone, the
// code in groups of four and the check, and asks the same Connect again,
// as an ask (again), three seconds after each answer, until cyfr answers
// with the CYFR open; Cancel stops asking and tells cyfr, which closes
// the link's tunnel.
test("a link's CYFR not letting this computer in shows its request and asks again until it does", async () => {
  const LINK = "cyfr://link/1/4000/tcabc"
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {cyfr: PRIVATE, join: {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z"}}
  const {$, went} = await chooser("", {}, join)
  $("address").value = LINK
  $("connect").fire("submit")
  await settled()
  assert.deepEqual(went.asked, [["/bootstrap/connect", {address: LINK}]])
  assert.deepEqual([$("join").hidden, $("choose").hidden], [false, true])
  assert.equal($("joining").textContent, PRIVATE)
  assert.equal($("request").textContent, join.join.request)
  assert.equal($("code").textContent, "0123 4567 89ab cdef")
  assert.equal($("check").textContent, "fedcba98")
  assert.equal($("relay").hidden, true, "the relay reached")
  $("copy").fire("click")
  await settled()
  assert.deepEqual(went.copied, [join.join.request], "Copy copies the request")
  assert.equal($("copied").textContent, "Copied.", "said beside Copy")
  assert.equal($("notice").textContent, "", "not in the notice below the request")
  const [svg] = $("qr").children
  assert.equal(svg.attributes.viewBox, "0 0 29 29")
  assert.deepEqual(svg.children.map((c) => [c.tag, c.attributes.d ?? c.attributes.width]), [["rect", "29"], ["path", "M4 4h1v1h-1z"]])
  assert.equal(await wait(went), 3000, "asked again after three seconds")
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/connect", {again: true, address: LINK}])
  assert.equal(went.timers.length, 1, "and again after that")
  $("unjoin").fire("click")
  await settled()
  assert.deepEqual(went.asked.at(-1), ["/bootstrap/cancel", {cyfr: PRIVATE}], "cyfr is told")
  await wait(went)
  assert.equal(went.asked.length, 3, "Cancel stops asking")
  assert.deepEqual([$("join").hidden, $("choose").hidden], [true, false])
})

// A link's CYFR, or the one an invitation at its browser address names, is
// joined at its Connect, the person's own press, with nothing asked after
// it: while it works the page says, as text, the account it joins as, which
// cyfr's first read names; an address typed says only that it connects.
test("a link's Connect joins at once, saying whom it joins as while it works", async () => {
  const LINK = "cyfr://link/1/4000/tcabc"
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {cyfr: PRIVATE, join: {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z"}}
  let answer
  const {$, went} = await chooser("", {account: "@ada <b>"}, OPEN, APP, {setup: {"/bootstrap/connect": [new Promise((resolve) => { answer = resolve })]}})
  $("address").value = LINK
  $("connect").fire("submit")
  await settled()
  assert.deepEqual(went.asked, [["/bootstrap/connect", {address: LINK}]], "the press is the yes: nothing else is sent")
  assert.equal($("notice").textContent, "Connecting as @ada <b>\u2026", "as text")
  assert.ok(!page.includes("Not now") && !page.includes("Join this CYFR"), "the page asks no question")
  answer(join)
  await settled()
  assert.deepEqual([$("join").hidden, $("choose").hidden], [false, true], "its request, until it lets this computer in")

  // An invitation at a CYFR's browser address joins as the account too.
  const invited = await chooser("", {account: "@ada"}, OPEN, APP, {setup: {"/bootstrap/connect": [new Promise(() => {})]}})
  invited.$("address").value = invitationAt
  invited.$("connect").fire("submit")
  await settled()
  assert.equal(invited.$("notice").textContent, "Connecting as @ada\u2026", "an invitation for a browser or a phone")

  const typed = await chooser("", {account: "@ada"}, OPEN, APP, {setup: {"/bootstrap/connect": [new Promise(() => {})]}})
  typed.$("address").value = "cyfr.example.com"
  typed.$("connect").fire("submit")
  await settled()
  assert.equal(typed.$("notice").textContent, "Connecting\u2026")
})

// A Connect pressed before cyfr's first read has answered: once it answers,
// the page says whom it joins as, and nothing of that read replaces what it
// says, fills the field, or opens another CYFR, until the Connect's own
// answer. However long the name, the sentence keeps one line, ending in an
// ellipsis.
test("a Connect pressed before the first read says whom it joins as once the read names the account, until its answer", async () => {
  const LINK = "cyfr://link/1/4000/tcabc"
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {cyfr: PRIVATE, join: {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z"}}
  let read, answer
  const {$, went} = await chooser("", new Promise((resolve) => { read = resolve }), OPEN, APP,
    {setup: {"/bootstrap/connect": [new Promise((resolve) => { answer = resolve })]}})
  $("address").value = LINK
  $("connect").fire("submit")
  await settled()
  assert.equal($("notice").textContent, "Connecting\u2026", "before the read")
  read({account: "@ana", cyfr: "https://kept.example.com", resume: "https://kept.example.com"})
  await settled()
  assert.deepEqual([$("notice").textContent, $("notice").className, $("address").value, $("connecting").disabled],
    ["Connecting as @ana\u2026", "one", LINK, true], "the read names the account, and the press is still answered")
  assert.deepEqual(went.asked, [["/bootstrap/connect", {address: LINK}]], "nothing else asked: the CYFR it would resume is not")
  answer(join)
  await settled()
  assert.deepEqual([$("join").hidden, $("choose").hidden], [false, true], "the Connect's answer shows")
  assert.match(asset("chooser.css"), /#notice\.one\{white-space:nowrap;overflow:hidden;text-overflow:ellipsis\}/, "one line, however long the name")
  assert.match(asset("chooser.css"), /main\{display:grid;grid-template-columns:minmax\(0,1fr\);/, "and the page no wider than the window for it")
})

test("a request the clipboard refuses says so, to copy it by hand", async () => {
  const join = {cyfr: "http://h-xeypbemm44chehc5.localhost:4000", join: {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef",
    check: "fedcba98", size: 29, path: "M4 4h1v1h-1z"}}
  const {$, went} = await chooser("", {}, join, undefined, {copy: false})
  $("address").value = "cyfr://link/1/4000/tcabc"
  $("connect").fire("submit")
  await settled()
  $("copy").fire("click")
  await settled()
  assert.deepEqual(went.copied, [])
  assert.equal($("copied").textContent, "The request could not be copied: select it and copy it.")
})

// The page's elements are found by id, the first of an id alone: an id
// two elements share leaves the second unwritten (the join's check was).
test("every id in the chooser's page names one element", () => {
  const ids = [...page.matchAll(/\bid="([^"]*)"/g)].map(([, id]) => id)
  assert.deepEqual(ids.filter((id, i) => ids.indexOf(id) !== i), [])
})

// While a Connect is in flight, Connect takes no press: the CYFR kept
// pressed by itself, Try again, and the person's own Connect alike.
test("while a Connect is in flight the Connect form takes no press", async () => {
  const {$, went} = await chooser("", {cyfr: HOME, resume: HOME}, {error: "It did not answer."})
  assert.equal($("connecting").disabled, false, "free once the CYFR kept answered")
  $("reopen").onclick()
  assert.equal($("connecting").disabled, true, "held while Try again asks")
  await settled()
  assert.equal($("connecting").disabled, false)
  $("connect").fire("submit")
  assert.equal($("connecting").disabled, true, "held while the person's Connect asks")
  await settled()
  assert.equal($("connecting").disabled, false)
  assert.equal(went.asked.length, 3)
})

// A CYFR that let this computer in once and is silent is opening while the
// app tries it by itself, for thirty seconds, asking again every three as
// ever; one waking or restarting is back within that, and never shows the
// page. Then it does not open for you now: the page names each case the app
// cannot tell apart, each with its own next step, the request under it for
// a device of the person's own; Cancel says the same. One that never let it
// in asks to be let in at once, and Cancel says it is not.
const OUT = "If you were blocked or are no longer in it, whoever runs it can tell you, and invite you again."
const ONE = "It may be off or out of reach: it then opens here by itself once it is back. " + OUT
const REFUSED = "It answered, and did not let this device in. " + OUT
const ONLY = "If only this device was taken off it, let it in again. "
test("a silent CYFR that let this computer in before is opening while the app tries it, then names each case, the request under it, and one that never did is asked", async () => {
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z"}
  for (const [before, title, cancelled] of [
    [true, "The CYFR at " + PRIVATE + " does not open for you now", "The CYFR at " + PRIVATE + " does not open for you now. " + ONE],
    [false, "Let this computer into the CYFR at " + PRIVATE, "This computer is not let in. Its request stays the same: connect again to show it."],
  ]) {
    const {$, went} = await chooser("", {}, {cyfr: PRIVATE, join: {...join, before}})
    $("address").value = "cyfr://link/1/4000/tcabc"
    $("connect").fire("submit")
    await settled()
    if (before) {
      assert.deepEqual([$("wait").hidden, $("which").textContent, $("join").hidden, $("choose").hidden], [false, PRIVATE, true, true], "opening, while the app tries it")
      assert.deepEqual(went.timers.map((t) => t.ms), [30000, 3000], "the trying's end, and the next ask")
      assert.equal(await wait(went), 30000)
    }
    const shown = $("letin").textContent + " " + $("joining").textContent + ($("noopen").hidden ? "" : $("noopen").textContent)
    assert.deepEqual([shown, $("request").textContent], [title, join.request])
    assert.deepEqual([$("silent").hidden, $("onlythis").hidden, $("invited").hidden, $("waiting").hidden, $("join").hidden, $("wait").hidden],
      [!before, !before, before, false, false, true])
    if (before) assert.equal($("silent").textContent, ONE)
    assert.ok(went.timers.some((t) => t.ms === 3000), "asking still, every three seconds")
    $("unjoin").fire("click")
    await settled()
    assert.equal($("notice").textContent, cancelled)
  }
  assert.match(words(page), /From a device of yours already in that CYFR, open Settings ?, then Devices ?, and scan this code, paste the request or type the code\./)
  assert.match(words(page), new RegExp(ONLY + "From a device of yours already in that CYFR"), "the request is for a device taken off, said as that case's step")
  // Someone not let in, a person removed among them, is sent for an
  // invitation, in the door's own words.
  assert.match(words(page), /Not in that CYFR, or no longer\? Ask whoever runs it for an invitation, and paste it under Connect to CYFR Server\./)
})

// A kept CYFR silent after a sleep, pressed again by the app (reopen): it is
// opening, with its name, while the app asks every three seconds, and opens
// once it answers, the page never shown.
test("a kept CYFR silent after a wake says it is opening until it answers, and never that it does not open", async () => {
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {cyfr: PRIVATE, join: {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z", before: true}}
  const {$, went} = await chooser("", {cyfr: PRIVATE, resume: PRIVATE, name: "The studio"}, OPEN, APP,
    {setup: {"/bootstrap/connect": [join, join, join, OPEN]}})
  for (let ask = 1; ask <= 3; ask++) {
    assert.deepEqual([$("wait").hidden, $("which").textContent, $("join").hidden], [false, "The studio", true], `opening after ask ${ask}`)
    assert.equal(went.timers.at(-1).ms, 3000)
    went.timers.push(...went.timers.splice(0, went.timers.length - 1))
    assert.equal(await wait(went), 3000)
  }
  assert.deepEqual(went.asked.map(([, b]) => b.again ?? false), [false, true, true, true], "the same asks as ever, no more")
  assert.equal($("join").hidden, true, "the CYFR opened, and the page never came")
})

// The thirty seconds change what is shown and nothing else: an ask in
// flight when they end is answered as ever, its refusal shown the moment
// it comes and no ask added; an ask queued keeps its time; and a refusal,
// or Cancel, before them leaves no timer behind.
test("the opening's end changes only what is shown: an ask queued or in flight goes on as it was", async () => {
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z", before: true}
  const silent = {cyfr: PRIVATE, join}, refused = {cyfr: PRIVATE, join: {...join, refused: true}}
  const run = async (went, ms) => {
    const t = went.timers.find((x) => x.ms === ms)
    went.timers = went.timers.filter((x) => x !== t)
    t.f()
    await settled()
  }
  // In flight: the poll begun at 27 s answers a refusal after 30 s.
  let answer
  const flight = await chooser("", {}, silent, APP, {setup: {"/bootstrap/connect": [silent, new Promise((resolve) => { answer = resolve })]}})
  flight.$("address").value = "cyfr://link/1/4000/tcabc"
  flight.$("connect").fire("submit")
  await settled()
  await run(flight.went, 3000)
  assert.equal(flight.went.asked.length, 2, "the poll is in flight")
  await run(flight.went, 30000)
  assert.deepEqual([flight.$("join").hidden, flight.$("wait").hidden, flight.$("silent").textContent], [false, true, ONE], "the page, and only that")
  assert.deepEqual(flight.went.timers, [], "no ask added by the opening's end")
  answer(refused)
  await settled()
  assert.equal(flight.$("silent").textContent, REFUSED, "the refusal is shown the moment it comes")
  assert.deepEqual([flight.went.timers, flight.went.asked.length], [[], 2], "and nothing more is asked")

  // Queued: the next ask keeps the time it was given.
  const queued = await chooser("", {}, silent)
  queued.$("address").value = "cyfr://link/1/4000/tcabc"
  queued.$("connect").fire("submit")
  await settled()
  const next = queued.went.timers.find((t) => t.ms === 3000)
  await run(queued.went, 30000)
  assert.deepEqual(queued.went.timers, [next], "the queued ask, the same one, and no other")

  // A refusal before the thirty seconds, and Cancel, clear the timer.
  const early = await chooser("", {}, silent, APP, {setup: {"/bootstrap/connect": [silent, refused]}})
  early.$("address").value = "cyfr://link/1/4000/tcabc"
  early.$("connect").fire("submit")
  await settled()
  const timer = early.went.timers.find((t) => t.ms === 30000)
  await run(early.went, 3000)
  assert.equal(early.$("silent").textContent, REFUSED)
  assert.ok(early.went.cleared.includes(timer) && !early.went.timers.includes(timer), "a refusal clears the opening's timer")
  const cancelled = await chooser("", {}, silent)
  cancelled.$("address").value = "cyfr://link/1/4000/tcabc"
  cancelled.$("connect").fire("submit")
  await settled()
  const held = cancelled.went.timers.find((t) => t.ms === 30000)
  cancelled.$("unjoin").fire("click")
  await settled()
  assert.ok(cancelled.went.cleared.includes(held) && !cancelled.went.timers.includes(held), "Cancel clears it")
})

// A CYFR that refused this computer at its door is asked nothing more by
// the page itself: it sets no next ask, so it takes none of that CYFR's
// joining places, and the page comes at once, saying it answered, each case
// with its step, and that a press opens it once a device allows the
// request. A silent one is asked again by itself and says so.
test("a CYFR that refused this computer at its door: its page comes at once, waits for nothing and asks nothing by itself", async () => {
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29, path: "M4 4h1v1h-1z", before: true}
  for (const refused of [true, false]) {
    const {$, went} = await chooser("", {}, {cyfr: PRIVATE, join: {...join, refused}})
    $("address").value = "cyfr://link/1/4000/tcabc"
    $("connect").fire("submit")
    await settled()
    assert.deepEqual([$("join").hidden, $("wait").hidden], [!refused, refused], `refused ${refused}: the page at once, or opening`)
    if (!refused) assert.equal(await wait(went), 30000)
    assert.deepEqual([$("join").hidden, $("silent").hidden, $("onlythis").hidden, $("waiting").hidden], [false, false, false, false], `refused ${refused}`)
    assert.equal($("silent").textContent, refused ? REFUSED : ONE, `refused ${refused}: the cases`)
    assert.equal($("waiting").textContent, refused ? "Once a device of yours allows it, press this CYFR in the list to open it."
      : "Waiting to be let in. The CYFR then opens here by itself.", `refused ${refused}: what the page says of opening`)
    assert.equal(went.timers.some((t) => t.ms === 3000), !refused, `refused ${refused}: a next ask`)
    $("unjoin").fire("click")
    await settled()
    assert.equal($("notice").textContent, "The CYFR at " + PRIVATE + " does not open for you now. " + (refused ? REFUSED : ONE), `refused ${refused}: Cancel`)
  }
})

test("a link's request whose relay this computer cannot reach says so beside it", async () => {
  const PRIVATE = "http://h-xeypbemm44chehc5.localhost:4000"
  const join = {cyfr: PRIVATE, join: {request: "cyfr-join/1/" + "ab".repeat(32), code: "0123456789abcdef", check: "fedcba98", size: 29,
    path: "M4 4h1v1h-1z", offline: true}}
  const {$} = await chooser("", {}, join)
  $("address").value = "cyfr://link/1/4000/tcabc"
  $("connect").fire("submit")
  await settled()
  assert.deepEqual([$("join").hidden, $("relay").hidden], [false, false])
})

// The Connect page is one column, the same with no CYFR and with some (the
// sketch's): its title, the user's own, is the one the rail's + is named by;
// where the link comes from, the field and Connect, a QR code read instead,
// and, under a line, a setup on this computer. The terminal names the page
// by that title (cmd/link.go linkShown: "In the CYFR app, under Connect to
// CYFR Server, …"). That cyfr access link show prints the link again is said
// where a link did not work, and only there.
test("the Connect page is one column: its title, where the link comes from, the field, a QR code, and a setup on this computer", () => {
  const named = [...readFileSync(new URL("../../cmd/link.go", import.meta.url), "utf8")
    .matchAll(/"In the CYFR app, under ([^,"]+), /g)].map(([, title]) => title)
  assert.equal(named.length, 2, "the terminal's sentence names the page, with a code and without")
  for (const title of new Set(named)) assert.match(page, new RegExp(`<h1>${title}</h1>`), "by the page's title")
  const choose = page.match(/<section id="choose">[\s\S]*?<\/section>/)?.[0] ?? ""
  assert.equal(words(choose), "Connect to CYFR Server Paste the link cyfr up gave you or an invitation, or type a CYFR's address. Connect " +
    "Have a QR code instead? Use the camera or choose a picture . Try again Don't have one? Set one up on this computer")
  assert.match(asset("rail.html"), /<a class="way" id="connect" href="\/rail\/connect" aria-label="Connect to CYFR Server" title="Connect to CYFR Server">/,
    "the rail's + is named by the page's title")
  assert.doesNotMatch(page, /<aside|access link show/, "no column beside it, and no word of the link shown again until a link did not work")
  assert.doesNotMatch(asset("chooser.css"), /aside|grid-template-columns:minmax\(0,1fr\) minmax\(0,1fr\)/, "nothing left of the column beside it")
})

test("a refused link's sentence draws in the warning colour, and one that says nothing failed does not", async () => {
  const refused = {error: "That link is not a CYFR's."}
  const {$} = await chooser("", {}, refused)
  $("address").value = "cyfr://not-one"
  $("connect").fire("submit")
  assert.deepEqual([$("notice").textContent, $("notice").className], ["Connecting…", "one"], "one line, no warning")
  await settled()
  assert.deepEqual([$("notice").textContent, $("notice").className, $("notice").children], [refused.error, "bad", []],
    "a refusal of no link's text says nothing of where to find it")
  const address = await chooser("", {}, refused)
  address.$("address").value = "https://cyfr.example.com"
  address.$("connect").fire("submit")
  await settled()
  assert.equal(address.$("notice").textContent, refused.error, "an address typed is no link: nothing of a link said")
})

// Where a link was not whole (unread), the page says where to find it again,
// by what its text says it is: a CYFR's own link, from the command on the
// computer that runs it, the command set as code; an invitation, from
// whoever invited the person, and no command on someone else's computer;
// and where its text says neither, both, in one sentence.
test("a link that was not whole says where to find it again: the command for a CYFR's own, whoever invited you for an invitation, both where it cannot tell", async () => {
  const cut = {error: "That is not a whole CYFR link. Copy it again, whole.", unread: true}
  const own = vector.link.slice(0, -5)
  const invitation = vector.link.replace("/setup#", "/invite#").slice(0, -5)
  for (const [kind, typed, words, codes] of [
    ["a CYFR's own", own, " To see it again, run cyfr access link show on the computer that runs that CYFR.", ["cyfr access link show"]],
    ["an invitation", invitation, " To get a new one, ask whoever invited you.", []],
    ["neither", "cyfr://link/1/4000/tc-cut-short", " To see it again, run cyfr access link show on the computer that runs that CYFR; for an invitation, ask whoever invited you.",
      ["cyfr access link show"]]
  ]) {
    const {$} = await chooser("", {}, cut)
    $("address").value = typed
    $("connect").fire("submit")
    await settled()
    assert.deepEqual([$("notice").textContent, $("notice").children.map((c) => [c.tag, c.textContent]), $("notice").className],
      [cut.error + words, codes.map((c) => ["code", c]), "bad"], kind)
  }
})

// What Connect answers is said in one place, right under its field and above
// what follows the form; every other screen says its sentence under it.
test("what Connect answers is said right under its field, the one place for it, and every other screen's sentence under that screen", () => {
  const css = asset("chooser.css")
  assert.equal(page.match(/id="notice"/g).length, 1, "one place")
  assert.match(css, /#choose\{display:contents\}/)
  assert.match(css, /#connect~\*\{order:3\}/)
  assert.match(css, /#notice\{order:2\}/)
  assert.ok(page.indexOf('id="notice"') > page.lastIndexOf("</section>"), "after every screen, the one Connect is among them")
})

// ---- the code reader ----

// A picture of `rows` as a QR code is shown: `scale` pixels a module, in a
// light quiet zone of four, dark on light, or light on dark (`light`) as a
// terminal draws one.
function codePicture(rows, {scale = 3, light = false} = {}) {
  const side = (rows.length + 8) * scale
  const pixels = new Uint8ClampedArray(side * side * 4)
  for (let y = 0; y < side; y++) {
    for (let x = 0; x < side; x++) {
      const dark = rows[Math.floor(y / scale) - 4]?.[Math.floor(x / scale) - 4] === "1"
      const v = dark !== light ? 20 : 235
      pixels.set([v, v, v, 255], (y * side + x) * 4)
    }
  }
  return {width: side, height: side, pixels}
}
const file = (picture, {size = 40_000, name = "code.png", type = "image/png"} = {}) => ({name, size, type, picture})
// The three ways a person gives the page a picture: dropped on it, pasted
// on it (a picture with no text), or chosen with Choose a picture.
const given = {
  dropped: ($, went, f) => went.on.drop({dataTransfer: {types: ["Files"], files: [f]}, preventDefault() { this.prevented = true }}),
  pasted: ($, went, f) => went.on.paste({clipboardData: {getData: () => "", files: [f]}, preventDefault() { this.prevented = true }}),
  chosen: ($, _went, f) => {
    $("browse").fire("click")
    assert.equal($("picture").clicked, 1, "Choose a picture opens the file chooser")
    $("picture").files = [f]
    $("picture").fire("change")
  }
}
const READ = "The link from the code is in the field above. Press Connect."
const said = ($) => [$("read").textContent, $("read").className ?? ""]

// What the page said of the field's text goes as the field changes, by a
// key, a paste or a picture's link: the line under it from a code read,
// the notice of a Connect refused, and Try again, which would ask for the
// text before. The box's screen, which has no reader, throws nothing.
test("a field changed takes away all that spoke of the text before: the line under it, the notice and Try again, on the box too", async () => {
  for (const [how, change] of Object.entries({typed: ($) => $("address").type("x"), pasted: ($) => $("address").paste("cyfr.example.com")})) {
    const {$, went} = await chooser("", {})
    given.dropped($, went, file(codePicture(vector.codes[0].rows)))
    await settled()
    assert.deepEqual(said($), [READ, ""], how)
    change($)
    assert.deepEqual(said($), ["", ""], how)
  }
  const REFUSED = "This invitation can no longer be used. Ask whoever invited you for a new one."
  const refused = await chooser("", {}, {error: REFUSED})
  refused.$("address").value = "cyfr://link/1/4000/tcabc"
  refused.$("connect").fire("submit")
  await settled()
  assert.equal(refused.$("notice").textContent, REFUSED)
  refused.$("address").type("d")
  assert.equal(refused.$("notice").textContent, "", "the refusal said of the text before")

  const resumed = await chooser("", {cyfr: HOME, resume: HOME}, {error: "It refused."})
  await settled()
  assert.deepEqual([resumed.$("reopen").hidden, resumed.$("notice").textContent], [false, "It refused."])
  resumed.$("address").type("x")
  assert.deepEqual([resumed.$("reopen").hidden, resumed.$("notice").textContent], [true, ""], "Try again of the CYFR before")

  const pictured = await chooser("", {}, {error: REFUSED})
  pictured.$("address").value = "https://old.example"
  pictured.$("connect").fire("submit")
  await settled()
  given.dropped(pictured.$, pictured.went, file(codePicture(vector.codes[0].rows)))
  await settled()
  assert.deepEqual([pictured.$("address").value, pictured.$("notice").textContent, said(pictured.$)], [vector.link, "", [READ, ""]],
    "a picture's link in place of the text refused")

  const onBox = await chooser("", {}, {error: REFUSED}, BOX)
  onBox.$("address").value = "https://old.example"
  onBox.$("connect").fire("submit")
  await settled()
  onBox.$("address").type("x")
  assert.equal(onBox.$("notice").textContent, "", "on the box")
})

// The link the terminal and Ways in show as a code reaches the field as a
// paste puts it, whichever way the picture comes and however the code is
// drawn, and goes to cyfr only by Connect, as the field's text does.
test("a picture of a CYFR's code puts its link in the field, for Connect to take as a pasted one", async () => {
  assert.equal(vector.link.length, 340)
  assert.deepEqual(vector.codes.map((c) => [c.level, c.version]), [["M", 14], ["L", 12]])
  for (const code of vector.codes) {
    for (const light of [false, true]) {
      for (const [how, give] of Object.entries(given)) {
        const why = `${code.level}, ${light ? "light on dark" : "dark on light"}, ${how}`
        const {$, went} = await chooser("", {})
        give($, went, file(codePicture(code.rows, {light})))
        assert.deepEqual(said($), ["Reading the picture…", ""], why)
        await settled()
        assert.equal($("address").value, vector.link, why)
        assert.deepEqual(said($), [READ, ""], why)
        assert.deepEqual(went.asked, [], `${why}: nothing is asked of cyfr before Connect`)
        $("connect").fire("submit")
        await settled()
        assert.deepEqual(went.asked, [["/bootstrap/connect", {address: vector.link}]], why)
      }
    }
  }
})

// What a code holds is untrusted: anything but a CYFR link (cyfr:, as cyfr
// tells one) or an invitation at a CYFR's address is said to be no CYFR
// link and goes nowhere, written as text; a text that names cyfr: but is no
// whole link goes to the field and is refused by cyfr at Connect, in the
// warning colour, as a pasted one is.
test("a code that is no CYFR link connects nothing and says so; a broken one is refused at Connect as a paste is", async () => {
  for (const text of ["https://cyfr.example.com", "https://cyfr.example.com/invite", "<b>cyfr</b>://link", "WIFI:S:home;T:WPA;P:x;;",
    " javascript:alert(1)", "ftp://cyfr.example.com/invite#" + "A".repeat(43), ""]) {
    const {$, went} = await chooser("", {}, OPEN, APP, {decoder: () => ({data: text})})
    $("address").value = "typed"
    given.dropped($, went, file(codePicture(vector.codes[0].rows)))
    await settled()
    assert.deepEqual(said($), ["That code is no CYFR link. A CYFR you are in opens by its address too: type it above.", "bad"], JSON.stringify(text))
    assert.equal($("address").value, "typed", "the field keeps what it held")
    assert.deepEqual(went.asked, [])
  }
  const broken = "cyfr://link/1/4000/tc-cut-short"
  const refusal = {error: "That is not a whole CYFR link. Copy it again, whole."}
  const {$, went} = await chooser("", {}, refusal, APP, {decoder: () => ({data: broken})})
  given.dropped($, went, file(codePicture(vector.codes[0].rows)))
  await settled()
  assert.equal($("address").value, broken)
  $("connect").fire("submit")
  await settled()
  assert.deepEqual(went.asked, [["/bootstrap/connect", {address: broken}]])
  assert.deepEqual([$("notice").textContent, $("notice").className], [refusal.error, "bad"])
})

// An invitation at a CYFR's address, as a CYFR's page draws it for a
// browser or a phone, reads as one: it goes to the field as a link does,
// whichever way the picture comes, and to cyfr only by Connect.
test("a code that holds an invitation at a CYFR's address puts it in the field, for Connect to take", async () => {
  assert.ok(invitationAt)
  for (const [how, give] of Object.entries(given)) {
    const {$, went} = await chooser("", {}, OPEN, APP, {decoder: () => ({data: invitationAt})})
    give($, went, file(codePicture(vector.codes[0].rows)))
    await settled()
    assert.equal($("address").value, invitationAt, how)
    assert.deepEqual(said($), [READ, ""], how)
    assert.deepEqual(went.asked, [], how)
    $("connect").fire("submit")
    await settled()
    assert.deepEqual(went.asked, [["/bootstrap/connect", {address: invitationAt}]], how)
  }
})

// Bounds: a file over 20 MB is not opened; one the engine cannot decode,
// a picture with no code and a decoder that fails are each said beside
// the reader; a picture is read at 1600 pixels on its longer side at most.
test("a picture with no code, a file that is no picture and one over 20 MB are refused beside the reader", async () => {
  const cases = [
    ["no code", file({width: 640, height: 480, pixels: new Uint8ClampedArray(640 * 480 * 4).fill(200)}), {},
      "No code could be read in that picture. Use one with the whole code in it, in focus."],
    ["no picture", file(null, {name: "notes.txt", type: "text/plain"}), {}, "That file is not a picture the app can open."],
    ["a decoder that fails", file(codePicture(vector.codes[0].rows)), {decoder: () => { throw new RangeError("no") }},
      "No code could be read in that picture. Use one with the whole code in it, in focus."]
  ]
  for (const [why, f, over, sentence] of cases) {
    const {$, went} = await chooser("", {}, OPEN, APP, over)
    given.dropped($, went, f)
    await settled()
    assert.deepEqual(said($), [sentence, "bad"], why)
    assert.deepEqual([$("address").value, went.asked], ["", []], why)
  }
  const {$, went} = await chooser("", {})
  given.dropped($, went, file(codePicture(vector.codes[0].rows), {size: 20e6 + 1}))
  await settled()
  assert.deepEqual(said($), ["That picture is over 20 MB. Use a smaller one.", "bad"])
  assert.deepEqual(went.opened, [], "never opened")
  given.dropped($, went, file({width: 4032, height: 3024, pixels: null}, {size: 20e6}))
  await settled()
  assert.deepEqual(went.read, [[1600, 1200]], "a large picture is read at 1600 pixels on its longer side")
})

// A Connect in flight takes no code, as its field takes no paste; a drop
// that carries no file is the field's own, and the page never opens a file
// in its place.
test("a picture given while a Connect is in flight is not read, and a drop of text is the field's", async () => {
  const {$, went} = await chooser("", {})
  $("connecting").disabled = true
  given.dropped($, went, file(codePicture(vector.codes[0].rows)))
  await settled()
  assert.deepEqual([said($), went.opened, $("address").value], [["", ""], [], ""])
  const text = {dataTransfer: {types: ["text/plain"], files: []}, prevented: false, preventDefault() { this.prevented = true }}
  went.on.dragover(text)
  went.on.drop(text)
  assert.equal(text.prevented, false, "a drop of text is left to the field")
  const picture = {dataTransfer: {types: ["Files"], files: []}, prevented: false, preventDefault() { this.prevented = true }}
  went.on.dragover(picture)
  assert.equal(picture.prevented, true, "a file is the page's to read, never opened in its place")
})

// A picture still being read when Connect is pressed, or when the page
// leaves Connect, says nothing once its read ends: no reading left behind,
// and its link goes nowhere.
test("a picture's read that ends after Connect was pressed or left leaves no sentence and fills nothing", async () => {
  const moved = {
    "Connect pressed": ($) => { $("connecting").disabled = true },
    "Connect left": ($) => { $("choose").hidden = true }
  }
  for (const [why, move] of Object.entries(moved)) {
    const {$, went} = await chooser("", {})
    $("address").value = "typed"
    given.dropped($, went, file(codePicture(vector.codes[0].rows)))
    assert.deepEqual(said($), ["Reading the picture…", ""], why)
    move($)
    await settled()
    assert.deepEqual([said($), $("address").value, went.opened], [["", ""], "typed", ["code.png"]], why)
  }
})

// The camera: asked for video alone, its frames read while Connect shows;
// a link seen is taken as a picture's is and the camera stops, its tracks
// ended, its preview gone.
test("the camera reads a code it is shown, then stops", async () => {
  const {$, went} = await chooser("", {}, OPEN, APP, {camera: {}})
  assert.equal($("camera").hidden, false, "offered where the engine has a camera")
  $("camera").fire("click")
  assert.deepEqual([said($), $("camera").disabled], [["Starting the camera…", ""], true])
  await settled()
  assert.deepEqual(JSON.parse(JSON.stringify(went.cameraAsked)), [{video: {width: {ideal: 1280}, height: {ideal: 720}}, audio: false}], "video alone")
  assert.deepEqual([$("seen").hidden, $("camera").textContent, $("camera").disabled], [false, "Close the camera", false])
  assert.deepEqual(said($), ["Hold the code up to the camera.", ""])
  assert.equal(await wait(went), 250, "no frame yet: it looks again")
  Object.assign($("seen"), codePicture(vector.codes[1].rows, {light: true}))
  $("seen").videoWidth = $("seen").videoHeight = $("seen").width
  delete $("seen").width
  delete $("seen").height
  assert.equal(await wait(went), 250)
  assert.equal($("address").value, vector.link)
  assert.deepEqual(said($), [READ, ""])
  assert.deepEqual(went.tracks.map((t) => t.stopped), [true], "the camera stopped")
  assert.deepEqual([$("seen").hidden, $("seen").srcObject, $("camera").textContent], [true, null, "Use the camera"])
  assert.equal(await wait(went), null, "and looks no more")
  assert.deepEqual(went.asked, [], "nothing asked of cyfr before Connect")
})

// A code the camera sees that is no CYFR link is said beside it, and
// the camera keeps looking.
test("the camera shown a code that is no CYFR link keeps looking", async () => {
  const {$, went} = await chooser("", {}, OPEN, APP, {camera: {}, decoder: () => ({data: "https://example.com"})})
  $("camera").fire("click")
  await settled()
  Object.assign($("seen"), {videoWidth: 640, videoHeight: 480, pixels: new Uint8ClampedArray(640 * 480 * 4)})
  assert.equal(await wait(went), 250)
  assert.deepEqual(said($), ["That code is no CYFR link. A CYFR you are in opens by its address too: type it above.", "bad"])
  assert.deepEqual([went.tracks[0].stopped, went.timers.length, $("address").value], [false, 1, ""])
})

// A camera unplugged while it reads closes the reader, saying what a
// computer with no camera is told, and looks no more.
test("a camera that goes while it reads closes the reader and says there is no camera", async () => {
  const {$, went} = await chooser("", {}, OPEN, APP, {camera: {}})
  $("camera").fire("click")
  await settled()
  went.tracks[0].onended()
  assert.deepEqual(said($), ["This computer has no camera.", "bad"])
  assert.deepEqual([$("seen").hidden, $("seen").srcObject, $("camera").textContent], [true, null, "Use the camera"])
  assert.equal(await wait(went), 250, "the look already set")
  assert.equal(await wait(went), null, "and none after it")
})

// The stream stops, and with it the camera's light, when the person closes
// the camera, when the page leaves Connect, when the page is hidden and
// when its document goes; a stream that arrives after Connect was left is
// stopped at once.
test("the camera stops when it is closed, when Connect is left or hidden, and when the page goes", async () => {
  const leave = {
    closed: ($) => $("camera").fire("click"),
    "Connect left": async ($, went) => { $("choose").hidden = true; await wait(went) },
    hidden: ($, went) => { went.document.hidden = true; went.on.visibilitychange() },
    "the page gone": ($, went) => went.onWindow.pagehide()
  }
  for (const [why, left] of Object.entries(leave)) {
    const {$, went} = await chooser("", {}, OPEN, APP, {camera: {}})
    $("camera").fire("click")
    await settled()
    assert.deepEqual(went.tracks.map((t) => t.stopped), [false], why)
    await left($, went)
    assert.deepEqual(went.tracks.map((t) => t.stopped), [true], why)
    assert.deepEqual([$("seen").hidden, $("seen").srcObject, $("camera").textContent], [true, null, "Use the camera"], why)
    if (why !== "the page gone") assert.deepEqual(said($), ["", ""], why)
    went.timers.length = 0
  }
  const {$, went} = await chooser("", {}, OPEN, APP, {camera: {}})
  $("camera").fire("click")
  $("choose").hidden = true
  await settled()
  assert.deepEqual([went.tracks.map((t) => t.stopped), $("seen").hidden, $("camera").disabled], [[true], true, false],
    "a stream that came after Connect was left")
})

// A camera refused, absent or busy is said beside its button; an engine
// with no way to a camera offers none.
test("a refused camera, or none, is said beside its button, and an engine with no camera offers none", async () => {
  for (const [name, sentence] of [
    ["NotAllowedError", "The camera was refused. Allow the CYFR app to use it in this computer's settings, or drop a picture of the code."],
    ["NotFoundError", "This computer has no camera."],
    ["NotReadableError", "The camera did not start. Another app may be using it."]
  ]) {
    const {$, went} = await chooser("", {}, OPEN, APP, {camera: {refuse: name}})
    $("camera").fire("click")
    await settled()
    assert.deepEqual(said($), [sentence, "bad"], name)
    assert.deepEqual([$("seen").hidden, $("camera").disabled, went.tracks], [true, false, []], name)
  }
  const none = (await chooser("", {})).$
  assert.equal(none("withcamera").hidden, true, "no way to a camera")
  assert.deepEqual([none("browse").hidden, none("browse").textContent], [false, "Choose a picture"], "a picture is read there all the same")
})

// A box's screen shows Connect before anyone has given a PIN: it offers no
// reader at all, so no file chooser opens the box's own files there by a
// press, a key or a script, nothing given the page is read, and Connect
// reads as it did before the reader, the pasted link's alone.
test("a box's screen offers no reader: no file chooser, nothing read, and Connect in the pasted link's words alone", async () => {
  const {$, went} = await chooser("", {}, OPEN, BOX, {camera: {}})
  for (const id of ["reader", "camera", "browse", "picture", "seen", "read"]) assert.equal($(id), undefined, `no ${id} in the page`)
  assert.deepEqual([went.on.paste, went.on.drop, went.on.dragover, went.onWindow.pagehide], [undefined, undefined, undefined, undefined],
    "nothing given the page is read")
  const shown = went.removed.toSorted((a, b) => b[0] - a[0]).reduce((html, [from, to]) => html.slice(0, from) + html.slice(to), page)
  assert.doesNotMatch(shown, /data-reader|type="file"|<video/, "every element of the reader is gone")
  assert.equal(words(shown.match(/<section id="choose">[\s\S]*?<\/section>/)[0]),
    "Connect to CYFR Server Paste the link cyfr up gave you or an invitation, or type a CYFR's address. Connect Try again Don't have one? Set one up on this computer",
    "no word of a code")
  $("address").value = vector.link
  $("connect").fire("submit")
  await settled()
  assert.deepEqual(went.asked, [["/bootstrap/connect", {address: vector.link}]], "a pasted link connects as before")
})
