// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {afterEach, beforeEach, mock, test} from "node:test"

import FlashAutoHide, {FADE_MS, SHOWN_MS} from "../../js/hooks/flash_auto_hide.js"

// A timer set while another fires runs on a later tick, as in a browser:
// each step below is its own tick.

// The flash's phx-click for a message: the dismissal naming it.
const click = (shown, kind = "info") =>
  `[["push",{"event":"flash:dismiss","value":{"key":"${kind}","shown":"${shown}"}}]]`

beforeEach(() => mock.timers.enable({apis: ["setTimeout"]}))
afterEach(() => mock.timers.reset())

// The hook as LiveView mounts it on a flash: the element with its
// phx-click, what the hook runs of it, and whether the element was
// removed behind the server's back.
function mount(shown, kind = "info", parentElement = null) {
  const ran = []
  const el = {
    parentElement,
    style: {},
    removed: false,
    attrs: {"phx-click": click(shown, kind), "data-kind": kind},
    getAttribute(name) {
      return this.attrs[name] ?? null
    },
    remove() {
      this.removed = true
    }
  }
  const hook = Object.create(FlashAutoHide)
  Object.assign(hook, {el, js: () => ({exec: (encoded) => ran.push(encoded)})})
  hook.mounted()
  return {hook, el, ran}
}

const state = ({el, ran}) => ({opacity: el.style.opacity, ran: [...ran], removed: el.removed})

test("a shown flash fades, then is dismissed by its own click, which asks the server", () => {
  const flash = mount("A")

  mock.timers.tick(SHOWN_MS - 1)
  assert.deepEqual(state(flash), {opacity: "", ran: [], removed: false})

  mock.timers.tick(1)
  assert.deepEqual(state(flash), {opacity: "0", ran: [], removed: false})

  mock.timers.tick(FADE_MS)
  assert.deepEqual(state(flash), {opacity: "0", ran: [click("A")], removed: false})
})

test("an error stays until the person dismisses it, whatever time passes", () => {
  const flash = mount("A", "error")

  mock.timers.tick(SHOWN_MS + FADE_MS + 1000)
  assert.deepEqual(state(flash), {opacity: "", ran: [], removed: false})

  flash.el.attrs["phx-click"] = click("B", "error")
  flash.hook.updated()
  mock.timers.tick(SHOWN_MS + FADE_MS + 1000)
  assert.deepEqual(state(flash), {opacity: "", ran: [], removed: false})
})

test("a new message in the flash's place shows again and is dismissed after its own time, " +
  "never by the old message's fade", () => {
  const flash = mount("A")
  mock.timers.tick(SHOWN_MS)
  assert.deepEqual(state(flash), {opacity: "0", ran: [], removed: false})

  flash.el.attrs["phx-click"] = click("B")
  flash.hook.updated()
  assert.deepEqual(state(flash), {opacity: "", ran: [], removed: false})

  mock.timers.tick(FADE_MS)
  assert.deepEqual(state(flash), {opacity: "", ran: [], removed: false})

  mock.timers.tick(SHOWN_MS - FADE_MS)
  assert.deepEqual(state(flash), {opacity: "0", ran: [], removed: false})

  mock.timers.tick(FADE_MS)
  assert.deepEqual(state(flash), {opacity: "0", ran: [click("B")], removed: false})
})

test("a patch that keeps the message keeps its fade", () => {
  const flash = mount("A")
  mock.timers.tick(SHOWN_MS - 1)
  flash.hook.updated()
  mock.timers.tick(1)
  mock.timers.tick(FADE_MS)
  assert.deepEqual(state(flash), {opacity: "0", ran: [click("A")], removed: false})
})

test("a flash the server removed first dismisses nothing", () => {
  const flash = mount("A")
  mock.timers.tick(SHOWN_MS)
  flash.hook.destroyed()
  mock.timers.tick(FADE_MS)
  assert.deepEqual(flash.ran, [])
})

// A success and an error of one group, as a page draws them: the success
// first, each with its own hook, mounted or updated in that order.
function group() {
  const flashes = []
  const parent = {
    querySelector: (selector) => flashes.find((el) => selector === `[data-kind="${el.attrs["data-kind"]}"]`) ?? null
  }
  const show = (kind, message) => {
    const shown = mount(message, kind, parent)
    flashes.push(shown.el)
    return shown
  }
  return {show, flashes}
}

test("a success ends the refusal shown before it, by the refusal's own dismissal", () => {
  const {show} = group()
  const refusal = show("error", "could not")
  const success = show("info", "done")

  assert.deepEqual(success.ran, [click("could not", "error")])
  assert.deepEqual(refusal.ran, [])

  // Another success in the same place ends a refusal that came between.
  refusal.el.attrs["phx-click"] = click("again could not", "error")
  refusal.hook.updated()
  success.el.attrs["phx-click"] = click("done at last")
  success.hook.updated()
  assert.deepEqual(success.ran.slice(1), [click("again could not", "error")])
})

test("a refusal that came with the success, or after it, stays", () => {
  const {show, flashes} = group()

  // Both in one patch: the error is in the page, its hook not yet run.
  flashes.push({attrs: {"data-kind": "error", "phx-click": click("with it", "error")},
    getAttribute(name) { return this.attrs[name] ?? null }})
  const success = show("info", "done")
  assert.deepEqual(success.ran, [])

  // After it, with the success still shown and patched as it was.
  flashes.length = 0
  flashes.push(success.el)
  show("error", "after it")
  success.hook.updated()
  assert.deepEqual(success.ran, [])
})

// Saved, refused, saved again in the same words within the first's time:
// the server's flash would not change for the second, so nothing would be
// drawn, had the refusal not ended the first.
test("a refusal ends the success shown before it, so the same success said again ends the refusal", async () => {
  const {show, flashes} = group()
  const first = show("info", "saved")
  await Promise.resolve()

  const refusal = show("error", "could not")
  assert.deepEqual(refusal.ran, [click("saved")])
  assert.deepEqual(first.ran, [])

  // The server cleared it, so the second is drawn anew.
  flashes.splice(flashes.indexOf(first.el), 1)
  assert.deepEqual(show("info", "saved").ran, [click("could not", "error")])
})

test("a success and a refusal of one patch both stay", async () => {
  const {show} = group()
  const success = show("info", "done")
  const refusal = show("error", "with it")
  await Promise.resolve()
  assert.deepEqual([success.ran, refusal.ran], [[], []])
})
