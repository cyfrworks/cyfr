// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, mock, test} from "node:test"

import {GAP_MS, MOVES_MS, sparkles} from "../../js/aqua_panel/sparkle.js"

// A strip of stars, each on a thread's icon or on a door at the foot, and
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
    observe(star) { this.watched.add(star) }
    unobserve(star) { this.watched.delete(star) }
    disconnect() { this.watched.clear() }
    see(star, isIntersecting = true) { this.fn([{target: star, isIntersecting}]) }
  }
})
afterEach(() => {
  mock.timers.reset()
  for (const name of ["window", "document", "IntersectionObserver"]) delete globalThis[name]
})

function star(name, {door = false} = {}) {
  return {
    name,
    moves: null,
    closest: () => (door ? {} : null),
    getClientRects: () => [{}],
    setAttribute(_, how) { this.moves = how },
    removeAttribute() { this.moves = null }
  }
}

function strip(...stars) {
  const root = {stars, querySelectorAll() { return this.stars }}
  const clock = sparkles(root)
  for (const each of stars) sight.see(each)
  return {root, clock, moving: () => root.stars.filter((s) => s.moves).map((s) => `${s.name} ${s.moves}`)}
}

test("of several that wait one moves at a time, each in its turn, and between turns none", () => {
  const s = strip(star("a"), star("b"), star("c"))
  assert.deepEqual(s.moving(), [], "a star there at the first paint brings no arrival")
  mock.timers.tick(GAP_MS)
  for (const name of ["a", "b", "c", "a"]) {
    assert.deepEqual(s.moving(), [`${name} turn`])
    mock.timers.tick(MOVES_MS.turn)
    assert.deepEqual(s.moving(), [])
    mock.timers.tick(GAP_MS - MOVES_MS.turn)
  }
})

test("a star a patch brings moves at once, and the clock starts again from it", () => {
  const a = star("a")
  const s = strip(a)
  mock.timers.tick(GAP_MS - 10)
  const b = star("b")
  s.root.stars = [a, b]
  s.clock.updated()
  assert.deepEqual(s.moving(), ["b arrive"])
  sight.see(b)
  mock.timers.tick(MOVES_MS.arrive)
  assert.deepEqual(s.moving(), [])
  mock.timers.tick(GAP_MS - MOVES_MS.arrive)
  assert.equal(s.moving().length, 1)
})

test("a door's star holds still while a thread's own is in sight, and takes the turn where none is", () => {
  const thread = star("thread")
  const door = star("door", {door: true})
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
  const a = star("a")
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
  const b = star("b")
  s.root.stars = [a, b]
  s.clock.updated()
  sight.see(b)
  mock.timers.tick(GAP_MS * 3)
  assert.deepEqual(s.moving(), [])
})

test("a star taken away while it moves leaves none moving, and the strip gone stops the clock", () => {
  const a = star("a")
  const b = star("b")
  const s = strip(a, b)
  mock.timers.tick(GAP_MS)
  assert.equal(a.moves, "turn")
  s.root.stars = [b]
  s.clock.updated()
  assert.equal(a.moves, null)
  assert.ok(!sight.watched.has(a))
  s.clock.destroyed()
  mock.timers.tick(GAP_MS * 3)
  assert.equal(b.moves, null)
  assert.deepEqual(Object.keys(heard), [])
})
