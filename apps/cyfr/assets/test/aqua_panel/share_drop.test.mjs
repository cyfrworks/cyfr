// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {beforeEach, describe, test} from "node:test"

import {ShareDrop, TINCTURE_TYPE, markDrags} from "../../js/hooks/share_drop.js"

// A document that keeps its listeners, as the page's.
function page() {
  const listeners = {}
  return {
    addEventListener: (type, fn) => (listeners[type] = fn),
    fire: (type, event) => listeners[type]?.(event)
  }
}

// What a drag carries between its start and its drop.
function transfer(entries = {}) {
  const data = {...entries}
  return {
    get types() {
      return Object.keys(data)
    },
    setData: (type, value) => (data[type] = value),
    getData: (type) => data[type] ?? "",
    effectAllowed: "none",
    dropEffect: "none"
  }
}

// An element of the shell carrying the drag's mark, or one that carries none.
function chip(reference) {
  const el = {dataset: reference ? {shareTincture: reference} : {}}
  el.closest = (selector) => (selector === "[data-share-tincture]" && reference ? el : null)
  return el
}

// The chat's drop target, its hook mounted, with what it pushed.
function chat() {
  const listeners = {}
  const pushed = []
  const hook = Object.create(ShareDrop)
  Object.assign(hook, {
    el: {addEventListener: (type, fn) => (listeners[type] = fn)},
    pushEvent: (event, payload) => pushed.push({event, payload})
  })
  hook.mounted()
  const event = (dataTransfer) => {
    const e = {dataTransfer, prevented: false, preventDefault() { this.prevented = true }}
    return e
  }
  return {
    pushed,
    over: (dataTransfer) => {
      const e = event(dataTransfer)
      listeners.dragover(e)
      return e.prevented
    },
    drop: (dataTransfer) => {
      const e = event(dataTransfer)
      listeners.drop(e)
      return e.prevented
    }
  }
}

const doc = page()
markDrags(doc)

// Each case starts with no drag of the page's own standing.
beforeEach(() => doc.fire("dragend", {}))

describe("a tincture dropped on a chat", () => {
  test("a drag begun on a shell chip and dropped on the chat pushes the reference", () => {
    const target = chat()
    const moving = transfer()
    doc.fire("dragstart", {target: chip("t:local.ledger"), dataTransfer: moving})

    assert.deepEqual(moving.types, [TINCTURE_TYPE])
    assert.equal(moving.getData(TINCTURE_TYPE), "t:local.ledger")
    assert.equal(target.over(moving), true)
    assert.equal(target.drop(moving), true)
    doc.fire("dragend", {})

    assert.deepEqual(target.pushed, [{event: "share_drop", payload: {tincture: "t:local.ledger"}}])
  })

  test("the same type and data from outside the page push nothing", () => {
    const target = chat()
    const outside = transfer({[TINCTURE_TYPE]: "t:local.ledger"})

    assert.equal(target.over(outside), false)
    assert.equal(target.drop(outside), false)
    assert.deepEqual(target.pushed, [])
  })

  test("a chip's drag cancelled, then an outside drop of the same data, pushes nothing", () => {
    const target = chat()
    doc.fire("dragstart", {target: chip("t:local.ledger"), dataTransfer: transfer()})
    doc.fire("dragend", {})

    const outside = transfer({[TINCTURE_TYPE]: "t:local.ledger"})
    assert.equal(target.over(outside), false)
    assert.equal(target.drop(outside), false)
    assert.deepEqual(target.pushed, [])
  })

  test("a drop naming another reference than the page's drag, and a drag of no chip, push nothing", () => {
    const target = chat()
    doc.fire("dragstart", {target: chip("t:local.ledger"), dataTransfer: transfer()})
    assert.equal(target.drop(transfer({[TINCTURE_TYPE]: "t:local.other"})), false)

    doc.fire("dragstart", {target: chip(null), dataTransfer: transfer()})
    assert.equal(target.drop(transfer({[TINCTURE_TYPE]: "t:local.ledger"})), false)
    assert.deepEqual(target.pushed, [])
  })
})
