// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// P17 (walk 22's presses): the restore checklist folded on one page stays
// folded on the next, until what it lists changes or the person opens it.

import {test} from "node:test"
import assert from "node:assert/strict"
import RestoreFold, {STORE} from "../../js/hooks/restore_fold.js"

class Storage {
  constructor() { this.map = new Map() }
  getItem(key) { return this.map.has(key) ? this.map.get(key) : null }
  setItem(key, value) { this.map.set(key, String(value)) }
  removeItem(key) { this.map.delete(key) }
}

// A checklist's details on one page, open as every page draws it.
function page(key, storage) {
  const listeners = {}
  const el = {
    open: true,
    dataset: {foldKey: key},
    addEventListener: (name, fn) => (listeners[name] = fn),
    removeEventListener: (name) => delete listeners[name]
  }
  const hook = Object.assign(Object.create(RestoreFold), {el, storage})
  hook.mounted()
  return {el, hook, toggle: (open) => { el.open = open; listeners.toggle() }}
}

test("folded on one page, the next page's checklist is folded too", () => {
  const storage = new Storage()
  const first = page("k1", storage)
  assert.equal(first.el.open, true)
  first.toggle(false)

  const next = page("k1", storage)
  assert.equal(next.el.open, false)
})

test("opened again, it opens on the next page", () => {
  const storage = new Storage()
  page("k1", storage).toggle(false)
  page("k1", storage).toggle(true)
  assert.equal(page("k1", storage).el.open, true)
  assert.equal(storage.getItem(STORE), null)
})

test("a list that changed opens, on the next page and on the one shown", () => {
  const storage = new Storage()
  page("k1", storage).toggle(false)
  assert.equal(page("k2", storage).el.open, true)

  const shown = page("k1", storage)
  assert.equal(shown.el.open, false)
  shown.el.dataset.foldKey = "k2"
  shown.hook.updated()
  assert.equal(shown.el.open, true)
})

test("storage that cannot be read keeps nothing, and the checklist opens", () => {
  const storage = {
    getItem() { throw new Error("denied") },
    setItem() { throw new Error("denied") },
    removeItem() { throw new Error("denied") }
  }
  const first = page("k1", storage)
  first.toggle(false)
  assert.equal(page("k1", storage).el.open, true)
})
