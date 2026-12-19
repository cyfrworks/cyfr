// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, mock, test} from "node:test"

import {GAP_MS, MOVES_MS, sparkles} from "../../js/aqua_panel/sparkle.js"

// A strip of marks, each on a thread's icon or on a door at the foot, and
// the browser around it: what is in sight, whether the page is hidden and
// whether less motion was asked for.
let heard, calm, sight
beforeEach(() => {
  mock.timers.enable({apis: ["setTimeout"]})
  heard = {}
  calm = {matches: false, addEventListener: (_, fn) => (heard.calm = fn), removeEventListener: () => delete heard.calm}
  globalThis.window = {matchMedia: () => calm}
  globalThis.document = {
    hidden: false,
    addEventListener: (type, fn) => (heard[type] = fn),
    removeEventListener: (type) => delete heard[type]
  }
  globalThis.IntersectionObserver = class {
    constructor(fn) {
      this.fn = fn
      this.watched = new Set()
      sight = this
    }
    observe(mark) { this.watched.add(mark) }
    unobserve(mark) { this.watched.delete(mark) }
    disconnect() { this.watched.clear() }
    see(mark, isIntersecting = true) { this.fn([{target: mark, isIntersecting}]) }
  }
})
afterEach(() => {
  mock.timers.reset()
  for (const name of ["window", "document", "IntersectionObserver"]) delete globalThis[name]
})

function mark(name, {door = false} = {}) {
  return {
    name,
    moves: null,
    closest: () => (door ? {} : null),
    getClientRects: () => [{}],
    setAttribute(_, how) { this.moves = how },
    removeAttribute() { this.moves = null }
  }
}

function strip(...marks) {
  const root = {marks, querySelectorAll() { return this.marks }}
  const clock = sparkles(root)
  for (const each of marks) sight.see(each)
  return {root, clock, moving: () => root.marks.filter((s) => s.moves).map((s) => `${s.name} ${s.moves}`)}
}

test("a turn comes every eight seconds", () => {
  assert.equal(GAP_MS, 8000)
  const s = strip(mark("a"), mark("b"))
  mock.timers.tick(7999)
  assert.deepEqual(s.moving(), [])
  mock.timers.tick(1)
  assert.deepEqual(s.moving(), ["a turn"])
  mock.timers.tick(7999)
  assert.deepEqual(s.moving(), [])
  mock.timers.tick(1)
  assert.deepEqual(s.moving(), ["b turn"])
})

test("a mark scrolled away in the middle of its turn stops, while another stays in sight", () => {
  const [a, b] = [mark("a"), mark("b")]
  const s = strip(a, b)
  mock.timers.tick(GAP_MS)
  assert.deepEqual(s.moving(), ["a turn"])
  sight.see(a, false)
  assert.deepEqual(s.moving(), [], "its turn ends as it leaves")
  mock.timers.tick(GAP_MS)
  assert.deepEqual(s.moving(), ["b turn"], "the next turn is one in sight's")
})

test("of several that wait one moves at a time, each in its turn, and between turns none", () => {
  const s = strip(mark("a"), mark("b"), mark("c"))
  assert.deepEqual(s.moving(), [], "a mark there at the first paint brings no arrival")
  mock.timers.tick(GAP_MS)
  for (const name of ["a", "b", "c", "a"]) {
    assert.deepEqual(s.moving(), [`${name} turn`])
    mock.timers.tick(MOVES_MS.turn)
    assert.deepEqual(s.moving(), [])
    mock.timers.tick(GAP_MS - MOVES_MS.turn)
  }
})

test("a mark a patch brings moves at once, and the clock starts again from it", () => {
  const a = mark("a")
  const s = strip(a)
  mock.timers.tick(GAP_MS - 10)
  const b = mark("b")
  s.root.marks = [a, b]
  s.clock.updated()
  assert.deepEqual(s.moving(), ["b arrive"])
  sight.see(b)
  mock.timers.tick(MOVES_MS.arrive)
  assert.deepEqual(s.moving(), [])
  mock.timers.tick(GAP_MS - MOVES_MS.arrive)
  assert.equal(s.moving().length, 1)
})

test("a door's mark holds still while a thread's own is in sight, and takes the turn where none is", () => {
  const thread = mark("thread")
  const door = mark("door", {door: true})
  const s = strip(thread, door)
  for (let i = 0; i < 3; i++) {
    mock.timers.tick(GAP_MS)
    assert.deepEqual(s.moving(), ["thread turn"])
  }
  sight.see(thread, false)
  mock.timers.tick(GAP_MS)
  assert.deepEqual(s.moving(), ["door turn"])
})

test("nothing moves in a hidden page, out of sight or with less motion asked for", () => {
  const a = mark("a")
  const s = strip(a)
  mock.timers.tick(GAP_MS)
  assert.deepEqual(s.moving(), ["a turn"])

  document.hidden = true
  heard.visibilitychange()
  assert.deepEqual(s.moving(), [])
  mock.timers.tick(GAP_MS * 3)
  assert.deepEqual(s.moving(), [])
  document.hidden = false
  heard.visibilitychange()
  mock.timers.tick(GAP_MS)
  assert.deepEqual(s.moving(), ["a turn"])

  sight.see(a, false)
  assert.deepEqual(s.moving(), [])
  mock.timers.tick(GAP_MS * 3)
  assert.deepEqual(s.moving(), [])

  sight.see(a)
  calm.matches = true
  heard.calm()
  const b = mark("b")
  s.root.marks = [a, b]
  s.clock.updated()
  sight.see(b)
  mock.timers.tick(GAP_MS * 3)
  assert.deepEqual(s.moving(), [])
})

test("a mark taken away while it moves leaves none moving, and the strip gone stops the clock", () => {
  const a = mark("a")
  const b = mark("b")
  const s = strip(a, b)
  mock.timers.tick(GAP_MS)
  assert.equal(a.moves, "turn")
  s.root.marks = [b]
  s.clock.updated()
  assert.equal(a.moves, null)
  assert.ok(!sight.watched.has(a))
  s.clock.destroyed()
  mock.timers.tick(GAP_MS * 3)
  assert.equal(b.moves, null)
  assert.deepEqual(Object.keys(heard), [])
})
