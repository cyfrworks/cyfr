// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import Walkthrough, {cardPlace, GOING_MS, LOST_MS} from "../../js/system_layer/walkthrough.js"

const box = (left, top, width, height) => ({left, top, width, height, right: left + width, bottom: top + height})
const DESK = box(0, 0, 1440, 900)
const HAND = box(0, 0, 390, 844)
const CARD = {width: 352, height: 210}

const apart = (place, ring) => {
  const card = box(place.left, place.top, CARD.width, CARD.height)
  return card.right <= ring.left || card.left >= ring.right || card.bottom <= ring.top || card.top >= ring.bottom
}

test("a card stands beside what it points at, never over it, and on the screen whole", () => {
  const strip = box(0, 0, 240, 900)
  const cases = [
    ["a tab of the strip", box(0, 5, 120, 54), DESK, {clear: strip}, "right"],
    ["the strip's foot", box(3, 850, 234, 47), DESK, {clear: strip}, "right"],
    ["a wide part of a page", box(387, 145, 906, 380), DESK, {}, "left"],
    ["the same where the page is narrow", box(270, 145, 740, 380), box(0, 0, 1024, 900), {}, "below"],
    ["the strip's foot in the hand", box(3, 733, 384, 58), HAND, {hand: true}, "above"],
    ["the strip's tabs in the hand", box(3, 3, 384, 58), HAND, {hand: true}, "below"],
    ["the message box in the hand", box(3, 770, 384, 60), HAND, {hand: true}, "above"]
  ]
  for (const [what, ring, view, more, side] of cases) {
    const place = cardPlace({ring, ...CARD, view, ...more})
    assert.equal(place.side, side, what)
    assert.ok(apart(place, ring), `${what}: over its target`)
    assert.ok(place.left >= 8 && place.top >= 8, `${what}: off the screen`)
    assert.ok(place.left + CARD.width <= view.right - 8 && place.top + CARD.height <= view.bottom - 8, `${what}: off the screen`)
    if (more.clear) assert.ok(place.left >= more.clear.right, `${what}: over the strip`)
  }
})

test("a target that leaves no room has the card at the foot, after the strip", () => {
  const strip = box(0, 0, 240, 900)
  const canvas = box(243, 3, 1194, 894)
  assert.deepEqual(cardPlace({ring: canvas, ...CARD, view: DESK, clear: strip}), {left: 254, top: 674})
  assert.deepEqual(cardPlace({ring: box(3, 60, 384, 780), ...CARD, view: HAND, hand: true}), {left: 16, top: 618})
  assert.deepEqual(cardPlace({ring: null, ...CARD, view: DESK}), {left: 16, top: 674})
})

// The page as the hook sees it: what stands on it by selector, each with its
// box, and what was heard of its presses.
let page

function element(rect, more = {}) {
  return {
    rect, style: {}, dataset: {}, parentElement: null, scrollTop: 0,
    getBoundingClientRect() { return this.rect },
    checkVisibility() { return this.rect !== null && !this.hidden },
    closest: () => null, querySelector: () => null, querySelectorAll: () => [],
    removeAttribute(name) { name === "style" ? (this.style = {}) : delete this.dataset[name.slice("data-".length)] },
    focus() { page.doc.activeElement = this; page.focused.push(this.name) },
    ...more
  }
}

beforeEach(() => {
  const doc = new EventTarget()
  const win = new EventTarget()
  const root = new Map()
  page = {doc, on: new Map(), kept: new Map(), now: 0, frames: [], focused: [], pushed: []}
  const body = {}
  Object.assign(doc, {
    body, activeElement: body,
    querySelector: (selector) => page.on.get(selector) || null,
    getElementById: (id) => page.on.get(`#${id}`) || null,
    documentElement: {style: {getPropertyValue: (k) => root.get(k) || "", setProperty: (k, v) => root.set(k, v)}}
  })
  page.room = () => root.get("--walkthrough-room") || ""
  page.foot = () => root.get("--walkthrough-foot") || ""
  Object.assign(win, {innerWidth: 1440, innerHeight: 900, location: {pathname: "/a/x", origin: "http://cyfr"}})
  globalThis.window = win
  globalThis.document = doc
  globalThis.getComputedStyle = (el) => ({overflowY: el.scrolls ? "auto" : "visible", paddingTop: `${el.padTop ?? 0}px`})
  globalThis.requestAnimationFrame = (act) => page.frames.push(act)
  globalThis.cancelAnimationFrame = () => { page.frames = [] }
  page.clock = performance.now
  performance.now = () => page.now
})

afterEach(() => {
  performance.now = page.clock
  for (const name of ["window", "document", "getComputedStyle", "requestAnimationFrame", "cancelAnimationFrame"]) delete globalThis[name]
})

function frame(ms = 16) {
  page.now += ms
  const acts = page.frames
  page.frames = []
  for (const act of acts) act(page.now)
}

// The hook on a step's card; `turn` is a patch of the server's.
function step(dataset) {
  const named = (name, drawn = true) => Object.assign(element(drawn ? box(0, 0, 80, 40) : null), {name})
  const parts = {
    '[data-test="walkthrough-next"]': named("next"),
    '[data-test="walkthrough-go"]': named("go", false)
  }
  const card = Object.assign(element(box(0, 0, CARD.width, CARD.height)), {name: "card", querySelector: (s) => parts[s] || null})
  const all = {"#walkthrough-card": card, "#walkthrough-ring": element(null), "#walkthrough-tip": element(null)}
  const words = [0, 1, 2].map((n) => ({dataset: {turn: String(n)}, hidden: n > 0}))
  const el = Object.assign(new EventTarget(), {
    dataset: {moves: "0", place: "strip", turns: '[{"when":null,"target":"#it"}]', keep: "[]", ...dataset},
    count: "7 of 10",
    querySelector: (s) => s === ".walkthrough-count" ? {textContent: el.count} : all[s],
    removeAttribute: card.removeAttribute,
    querySelectorAll: () => words
  })
  const hook = Object.assign(Object.create(Walkthrough), {
    el,
    pushEventTo: (to, event, params, answered) => {
      page.pushed.push([to, event, params])
      page.answered = answered
    },
    js: () => ({
      navigate: (to) => page.pushed.push(["navigate", to]),
      ignoreAttributes: (of, names) => page.kept.set(of, names)
    })
  })
  page.on.set("#walkthrough", el)
  for (const [selector, part] of Object.entries(all)) page.on.set(selector, part)
  hook.mounted()
  const ring = all["#walkthrough-ring"]
  return {hook, el, words, card, ring, tip: all["#walkthrough-tip"], turn: (data) => { Object.assign(el.dataset, data); hook.updated() }}
}

test("the ring and the card follow their target on every frame", () => {
  const it = element(box(400, 300, 200, 40))
  page.on.set("#it", it)
  const {ring, card, tip} = step()
  frame()
  assert.deepEqual([ring.style.left, ring.style.top, ring.style.width, ring.style.height], ["395px", "295px", "210px", "50px"])
  assert.equal(card.style.left, "619px")
  assert.equal(tip.dataset.side, "right")
  it.rect = box(400, 500, 200, 40)
  frame()
  assert.equal(ring.style.top, "495px")
  assert.equal(card.style.top, "495px")
})

test("a target gone a moment is waited for; one that stays gone offers the way there", () => {
  const it = element(box(400, 300, 200, 40))
  page.on.set("#it", it)
  const {el, ring} = step()
  frame()
  page.on.delete("#it")
  frame(LOST_MS - 100)
  assert.equal(ring.style.visibility, "hidden")
  assert.equal(el.dataset.away, undefined)
  frame(200)
  assert.equal(el.dataset.away, "true")
  page.on.set("#it", it)
  frame()
  assert.equal(el.dataset.away, undefined)
})

// The server's answer drawn over the card, as LiveView draws it: the hook is
// given it first, then every attribute its markup does not hold goes, but
// those it was told to leave.
function redrawn({hook, el, ring, card, tip}, {count = el.count, ...data} = {}) {
  const given = {moves: el.dataset.moves, place: el.dataset.place, turns: el.dataset.turns, keep: el.dataset.keep, ...data}
  hook.beforeUpdate({dataset: given, querySelector: () => count && {textContent: count}})
  for (const part of [el, ring, card, tip]) {
    const left = page.kept.get(part) || []
    for (const name of Object.keys(part.dataset)) if (!left.includes(`data-${name}`)) delete part.dataset[name]
    if (!left.includes("style")) part.style = {}
  }
  el.count = count
  Object.assign(el.dataset, given)
  hook.updated()
}

test("the server's answer leaves the card where it stands, with its way there, before any frame", () => {
  const it = element(box(400, 300, 200, 40))
  page.on.set("#it", it)
  const at = step({turns: '[{"when":null,"target":"#none"},{"when":"#it","target":"#it"}]'})
  const {el, ring, card, tip} = at
  const drawn = () => structuredClone([el.dataset, ring.style, card.style, tip.style, tip.dataset])
  frame()
  assert.equal(el.dataset.met, "true")
  assert.equal(ring.style.visibility, "visible")
  assert.equal(tip.dataset.side, "right")
  let before = drawn()
  redrawn(at)
  assert.deepEqual(drawn(), before)

  page.on.delete("#it")
  frame(LOST_MS + 100)
  assert.equal(el.dataset.away, "true")
  assert.equal(card.style.visibility, "visible")
  before = drawn()
  redrawn(at)
  assert.deepEqual(drawn(), before)
})

test("another step's drawing takes off what was written for the one before, before any frame", () => {
  const away = () => {
    const at = step()
    frame(GOING_MS + 100)
    assert.equal(at.el.dataset.away, "true")
    assert.equal(at.card.style.visibility, "visible")
    return at
  }
  const bare = ({el, ring, card, tip}, what) => {
    assert.equal(el.dataset.away, undefined, `${what}: the way there of the step before`)
    assert.equal(el.dataset.met, undefined, `${what}: done, as the step before`)
    assert.deepEqual([ring.style, card.style, tip.style, tip.dataset], [{}, {}, {}, {}], `${what}: the place of the step before`)
  }
  const moved = away()
  redrawn(moved, {count: "6 of 10", moves: "1"})
  bare(moved, "a press")
  // A view that joined again counts its moves from none.
  const joined = away()
  redrawn(joined, {count: "8 of 10"})
  bare(joined, "a view joined again further on")
  const left = away()
  redrawn(left, {count: null})
  bare(left, "the walkthrough left")

  const it = element(box(400, 300, 200, 40))
  page.on.set("#it", it)
  const done = step({turns: '[{"when":null,"target":"#none"},{"when":"#it","target":"#it"}]'})
  frame()
  assert.deepEqual([done.el.dataset.met, done.tip.dataset.side], ["true", "right"])
  redrawn(done, {count: "8 of 10", moves: "1"})
  bare(done, "a step done")
  const offered = step({offer: ""})
  offered.el.count = "1 of 10"
  frame()
  assert.equal(offered.card.style.visibility, "visible")
  redrawn(offered, {moves: "1"})
  bare(offered, "the offer taken")
})

test("the first frame with the way there has the card where it stays", () => {
  const {el, card} = step()
  // The way there takes a line of its own in the card.
  card.getBoundingClientRect = () => box(0, 0, CARD.width, CARD.height + (el.dataset.away ? 44 : 0))
  frame()
  const without = parseInt(card.style.top)
  frame(GOING_MS + 100)
  assert.equal(el.dataset.away, "true")
  assert.equal(parseInt(card.style.top), without - 44)
  const first = {...card.style}
  frame()
  assert.deepEqual({...card.style}, first)
})

test("a target gone away is said to the server once, and again only after it was back", () => {
  const it = element(box(400, 300, 200, 40))
  page.on.set("#it", it)
  const {el} = step()
  frame()
  page.on.delete("#it")
  frame(LOST_MS + 100)
  frame()
  assert.deepEqual(page.pushed.splice(0), [[el, "away", {}]])
  page.on.set("#it", it)
  frame()
  page.on.delete("#it")
  frame(LOST_MS + 100)
  assert.deepEqual(page.pushed, [[el, "away", {}]])
})

test("under Settings only a part of Settings is before the person", () => {
  page.on.set("#it", element(box(0, 0, 120, 44)))
  page.on.set("#settings-overlay", element(DESK))
  const {el, ring} = step()
  frame(GOING_MS + 100)
  assert.equal(ring.style.visibility, "hidden")
  assert.equal(el.dataset.away, "true")
  assert.equal(page.foot(), "240px")
})

// A page of Settings beside its list, `rows` the box of what the step
// points at, in a page that ends above what the card takes of its foot.
function settings(width, height, {list, rows}) {
  Object.assign(globalThis.window, {innerWidth: width, innerHeight: height})
  page.on.set("#settings-overlay", element(box(0, 0, width, height)))
  page.on.set("#settings-list", element(list))
  const main = element(null, {scrolls: true})
  main.getBoundingClientRect = () => box(list ? list.width : 0, 56, width - (list ? list.width : 0), height - 56 - parseInt(page.foot() || "0"))
  const it = element(rows, {parentElement: main, closest: () => ({})})
  it.getBoundingClientRect = () => ({...it.rect, top: it.rect.top - main.scrollTop, bottom: it.rect.bottom - main.scrollTop})
  page.on.set("#it", it)
  return main
}

test("a list that leaves the card no room is read and pressed above it: the page ends where the card begins", () => {
  for (const [width, height, at] of [
    [1280, 800, {list: box(0, 0, 240, 800), rows: box(345, 170, 890, 574)}],
    [390, 844, {list: null, rows: box(16, 80, 358, 900)}],
    // In the hand and still wide enough for Settings' list beside the page.
    [844, 600, {list: box(0, 0, 240, 600), rows: box(272, 170, 540, 574)}]
  ]) {
    const main = settings(width, height, at)
    const {card, ring, hook} = step()
    for (let n = 0; n < 4; n += 1) frame()
    const top = parseInt(card.style.top)
    assert.equal(page.foot(), "240px", `${width}: the page gave the card its foot`)
    assert.equal(page.room(), "")
    assert.ok(main.getBoundingClientRect().bottom <= top, `${width}: the card lies over the page`)
    assert.ok(parseInt(ring.style.top) + parseInt(ring.style.height) <= top, `${width}: the card lies over the ring`)
    if (at.list) assert.ok(parseInt(card.style.left) >= at.list.right, `${width}: the card lies over Settings' list`)
    hook.destroyed()
    assert.equal(page.foot(), "")
  }
})

test("where Settings' list is all the screen shows, the card and its way there are on the screen", () => {
  for (const [width, height] of [[390, 844], [360, 640], [700, 900]]) {
    Object.assign(globalThis.window, {innerWidth: width, innerHeight: height})
    page.on.set("#settings-overlay", element(box(0, 0, width, height)))
    page.on.set("#settings-list", element(box(0, 0, width, height)))
    const {card, el, hook} = step({place: "page", page: "/a/x/aqua"})
    card.rect = box(0, 0, Math.min(CARD.width, width - 32), CARD.height)
    frame()
    frame(GOING_MS + 100)
    const left = parseInt(card.style.left)
    assert.equal(el.dataset.away, "true")
    assert.equal(card.style.visibility, "visible")
    assert.ok(left >= 8 && left + card.rect.width <= width - 8, `${width}: from ${left}`)
    hook.destroyed()
  }
})

test("over Settings a card beside its target takes nothing of the page's end", () => {
  settings(1280, 800, {list: box(0, 0, 240, 800), rows: box(345, 170, 890, 120)})
  const {tip} = step()
  frame()
  frame()
  assert.equal(tip.dataset.side, "below")
  assert.equal(page.foot(), "")
  assert.equal(page.room(), "240px")
})

test("an offer nobody answered is drawn only where what it points at is", () => {
  const it = element(box(0, 0, 120, 44))
  page.on.set("#it", it)
  page.on.set("#settings-overlay", element(DESK))
  const {el, card} = step({offer: ""})
  frame(GOING_MS + 100)
  assert.equal(card.style.visibility, "hidden")
  assert.equal(el.dataset.away, undefined)
  assert.equal(page.room(), "")
  assert.deepEqual(page.focused, [])
  page.on.delete("#settings-overlay")
  frame()
  assert.equal(card.style.visibility, "visible")
  assert.deepEqual(page.focused, ["card"])
})

test("a target is kept in sight while its page still draws itself, until the person moves it", () => {
  const within = element(box(240, 0, 1200, 900), {scrolls: true})
  const it = element(box(400, 1400, 600, 80), {parentElement: within})
  page.on.set("#it", it)
  step()
  frame()
  assert.equal(within.scrollTop, 1376)
  // What stands over it grows.
  it.rect = box(400, 1000, 600, 80)
  frame()
  assert.equal(within.scrollTop, 1376 + 976)
  it.rect = box(400, 1000, 600, 80)
  globalThis.window.dispatchEvent(new Event("wheel"))
  frame()
  assert.equal(within.scrollTop, 1376 + 976)
})

// A scroller's top padding is room kept for what stands over the page's
// top, Settings' close at a desk: the ring is brought below it, and one
// drawn inside it is brought out.
test("a target is brought below its scroller's top padding, clear of what stands over it", () => {
  const within = element(box(240, 0, 1200, 900), {scrolls: true, padTop: 64})
  const it = element(box(400, 1400, 600, 80), {parentElement: within})
  page.on.set("#it", it)
  step()
  frame()
  assert.equal(within.scrollTop, 1400 - 64)
  it.rect = box(400, 30, 600, 80)
  frame()
  assert.equal(within.scrollTop, 1400 - 64 + 30 - 64, "one inside the padding is brought below it")
})

// The page's title stands over its first section, and is seen with it.
test("a target that stands in sight at its page's top is shown there, with what stands over it", () => {
  const within = element(box(240, 0, 1200, 552), {scrolls: true, padTop: 64})
  within.scrollTop = 86
  const it = element(box(400, 150 - 86, 600, 546), {parentElement: within})
  page.on.set("#it", it)
  step()
  frame()
  assert.equal(within.scrollTop, 0)
})

// The privacy note between the card and the message box: a tip there would
// point at the note.
test("the card's tip is drawn only where the ring is what it touches", () => {
  const ring = box(3, 745, 384, 90)
  const noted = cardPlace({ring, keep: box(3, 677, 384, 158), ...CARD, view: HAND, hand: true})
  assert.equal(noted.side, "above")
  assert.equal(noted.tip, null)
  assert.equal(typeof cardPlace({ring, ...CARD, view: HAND, hand: true}).tip, "number")

  globalThis.window.innerWidth = 390
  globalThis.window.innerHeight = 844
  page.on.set("#it", element(box(0, 750, 390, 80)))
  page.on.set("#note", element(box(0, 680, 390, 70)))
  const {tip} = step({keep: '["#note"]'})
  frame()
  assert.equal(tip.dataset.side, undefined)
  page.on.delete("#note")
  frame()
  assert.equal(tip.dataset.side, "above")
})

test("the ring is left open where its page cuts the target, and closed where it ends in sight", () => {
  const within = element(box(240, 0, 1200, 900), {scrolls: true})
  const it = element(box(400, 100, 600, 1400), {parentElement: within})
  page.on.set("#it", it)
  const at = step()
  frame()
  assert.equal(at.ring.dataset.cut, "true")
  // The server's answer to the same step leaves it so.
  redrawn(at)
  assert.equal(at.ring.dataset.cut, "true")
  it.rect = box(400, 100, 600, 300)
  frame()
  assert.equal(at.ring.dataset.cut, undefined)
})

// Moved further it would cut the page's own words over it and show no end.
test("a target too tall to be seen whole is left where it begins in sight, and brought up from the foot", () => {
  const within = element(box(240, 0, 1200, 900), {scrolls: true})
  const it = element(box(400, 300, 600, 1400), {parentElement: within})
  page.on.set("#it", it)
  step()
  frame()
  assert.equal(within.scrollTop, 0)
  it.rect = box(400, 700, 600, 1400)
  frame()
  assert.equal(within.scrollTop, 700 - 24)
})

test("a press goes to the step's place, one thing after another, and a page opened again goes nowhere", () => {
  page.on.set("#settings-overlay", element(DESK))
  const {turn} = step()
  frame()
  assert.deepEqual(page.pushed, [])

  // Settings is closed once, and the panel asked only when it is.
  turn({moves: "1", place: "messages"})
  frame()
  frame()
  assert.deepEqual(page.pushed.splice(0), [["#shell-page", "show_canvas", {}]])
  page.on.delete("#settings-overlay")
  frame()
  frame()
  assert.deepEqual(page.pushed.splice(0), [["#aqua-panel-root", "today", {}]])

  turn({moves: "2", place: "page", page: "/a/x/aqua"})
  frame()
  frame()
  assert.deepEqual(page.pushed.splice(0), [["navigate", "/a/x/aqua"]])

  // A view that joined again counts from none.
  turn({moves: "0", place: "strip"})
  frame()
  assert.deepEqual(page.pushed, [])
})

test("a part of a page its address names is opened by the address, on the page already and on the way to it", () => {
  const heard = []
  globalThis.window.addEventListener("hashchange", () => heard.push(globalThis.window.location.hash))
  globalThis.window.history = {state: 1, replaceState: (_state, _title, hash) => { globalThis.window.location.hash = hash }}
  const {turn} = step()

  turn({moves: "1", place: "page", page: "/a/x/aqua#aqua-permissions"})
  frame()
  assert.deepEqual(page.pushed, [["navigate", "/a/x/aqua#aqua-permissions"]])
  // The page opened by that address reads it itself.
  globalThis.window.location.pathname = "/a/x/aqua"
  frame()
  assert.deepEqual(heard, [])

  turn({moves: "2", place: "page", page: "/a/x/aqua"})
  frame()
  turn({moves: "3", place: "page", page: "/a/x/aqua#aqua-permissions"})
  frame()
  frame()
  assert.deepEqual(heard, ["#aqua-permissions"])
  assert.equal(page.pushed.length, 1)
})

test("in the hand a press turns the screen to the strip, the messages or the canvas; the desk shows all three", () => {
  const {turn} = step()
  turn({moves: "1", place: "canvas"})
  frame()
  assert.deepEqual(page.pushed, [])
  globalThis.window.innerWidth = 390
  turn({moves: "2", place: "canvas"})
  frame()
  turn({moves: "3", place: "strip"})
  frame()
  assert.deepEqual(page.pushed, [["#aqua-panel-root", "side", {side: "canvas"}], ["#aqua-panel-root", "strip", {}]])
})

test("the card a page opens with takes the focus only where nothing has it; a press's step has it on its button", () => {
  page.on.set("#it", element(box(400, 300, 200, 40)))
  const first = step()
  frame()
  assert.deepEqual(page.focused.splice(0), ["card"])
  first.turn({moves: "1"})
  frame()
  assert.deepEqual(page.focused.splice(0), ["next"])
  frame()
  assert.deepEqual(page.focused, [])
  first.hook.destroyed()

  page.doc.activeElement = element(box(0, 0, 10, 10))
  step()
  frame()
  assert.deepEqual(page.focused, [])
})

test("a step the panel turns to has the focus after the panel, which moves it as it turns", () => {
  page.on.set("#it", element(box(400, 300, 200, 40)))
  const {turn} = step()
  frame()
  page.focused.length = 0
  turn({moves: "1", place: "messages"})
  frame()
  frame()
  assert.deepEqual(page.focused, [])
  page.answered()
  frame()
  assert.deepEqual(page.focused, ["next"])
})

test("Escape in the card leaves the walkthrough, once, and takes the key with it", () => {
  const {el} = step()
  const escape = new Event("keydown", {cancelable: true})
  Object.defineProperty(escape, "key", {value: "Escape"})
  el.dispatchEvent(escape)
  assert.equal(escape.defaultPrevented, true)
  assert.deepEqual(page.pushed, [[el, "leave", {}]])
})

test("a step takes the turn its page is at: what it points at, its words, and at the last that it is done", () => {
  const at = {"#first": 100, "#second": 300, "#third": 500}
  for (const [name, top] of Object.entries(at)) page.on.set(name, element(box(400, top, 200, 40)))
  const turns = [{when: null, target: "#first"}, {when: "#chosen", target: "#second"}, {when: "#done", target: "#third"}]
  const {el, ring, words} = step({turns: JSON.stringify(turns)})
  const now = () => [ring.style.top, words.findIndex((w) => !w.hidden), words.filter((w) => !w.hidden).length, el.dataset.met]
  frame()
  assert.deepEqual(now(), ["95px", 0, 1, undefined])
  page.on.set("#chosen", element(null))
  frame()
  assert.deepEqual(now(), ["295px", 1, 1, undefined])
  page.on.set("#done", element(null))
  page.on.delete("#chosen")
  frame()
  assert.deepEqual(now(), ["495px", 2, 1, "true"])
})

test("the card stays off what stands beside its target, and points at the target", () => {
  globalThis.window.innerWidth = 390
  globalThis.window.innerHeight = 667
  page.on.set("#it", element(box(0, 573, 390, 94)))
  page.on.set("#note", element(box(0, 490, 390, 83)))
  const {card, ring} = step({keep: '["#note", "#gone"]'})
  frame()
  assert.equal(ring.style.top, "568px")
  assert.equal(card.style.top, `${490 - 14 - CARD.height}px`)
  page.on.delete("#note")
  frame()
  assert.equal(card.style.top, `${568 - 14 - CARD.height}px`)
})
