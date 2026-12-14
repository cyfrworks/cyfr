// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The shipped vault page (seed/entries/local/t/vault/), run against a page
// of stand-in elements and a stand-in `window.cyfr`: what the person reads
// after a read of the vault is refused, as a window hidden behind another
// is refused until it is shown again.

import {test, mock} from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

const VAULT = new URL("../../../../../seed/entries/local/t/vault/0.4.0/vault.js", import.meta.url)
const SUSPENDED = "This frame is suspended — it opens nothing until it is shown again"

// An element as the page uses one: its text, value, children and listeners.
function element(tag = "div") {
  const listeners = new Map()
  return {
    tag,
    textContent: "",
    value: "",
    className: "",
    disabled: false,
    dataset: {},
    children: [],
    append(...nodes) {
      this.children.push(...nodes)
    },
    replaceChildren(...nodes) {
      this.children = nodes
    },
    addEventListener(type, listener) {
      listeners.set(type, listener)
    },
    press(type, event = {}) {
      return listeners.get(type)?.({preventDefault() {}, ...event})
    },
    focus() {}
  }
}

// Runs the page once, its reads answered in turn by `answers`: an Error is
// a refusal, anything else the answer. Answers the page's elements.
async function open(answers) {
  const ids = ["add-name", "add-button", "refresh-button", "entries-body", "entries-empty", "status"]
  const page = Object.fromEntries(ids.map((id) => [id, element()]))
  const reads = []
  globalThis.document = {getElementById: (id) => page[id], createElement: element}
  globalThis.window = {
    cyfr: {
      ready() {},
      action(name, args) {
        reads.push(name)
        const answer = answers.shift()
        return answer instanceof Error ? Promise.reject(answer) : Promise.resolve(answer)
      }
    }
  }
  // The page's script, run afresh each time as the frame runs it.
  new Function(readFileSync(VAULT, "utf8"))()
  await settled()
  return {page, reads}
}

const settled = () => new Promise((resolve) => setImmediate(resolve))
const names = (page) => page["entries-body"].children.map((row) => row.dataset.entry)
const entry = {name: "github", kind: "secret", status: "active", bound: false, updated_at: null}

test("a read refused while the window is hidden is read again, and the refusal's words go once it reads", async (t) => {
  mock.timers.enable({apis: ["setTimeout"]})
  t.after(() => mock.timers.reset())

  const {page, reads} = await open([new Error(SUSPENDED), new Error(SUSPENDED), {entries: [entry]}])
  assert.equal(page.status.textContent, `The vault could not be read: ${SUSPENDED}`)
  assert.deepEqual(names(page), [])

  // Still hidden at the first try again: refused, and tried later still.
  mock.timers.tick(1000)
  await settled()
  assert.equal(reads.length, 2)
  assert.equal(page.status.textContent, `The vault could not be read: ${SUSPENDED}`)

  // Shown again by the next try: it reads, and says nothing of the refusal.
  mock.timers.tick(2000)
  await settled()
  assert.equal(reads.length, 3)
  assert.deepEqual(names(page), ["github"])
  assert.equal(page.status.textContent, "")

  // Once read, it reads nothing more on its own.
  mock.timers.tick(60000)
  await settled()
  assert.equal(reads.length, 3)
})

test("Refresh while a try again waits reads once, and the wait it replaces does not read again", async (t) => {
  mock.timers.enable({apis: ["setTimeout"]})
  t.after(() => mock.timers.reset())

  const {page, reads} = await open([new Error(SUSPENDED), {entries: [entry]}])
  await page["refresh-button"].press("click")
  await settled()
  assert.equal(page.status.textContent, "Read again.")
  assert.deepEqual(names(page), ["github"])

  mock.timers.tick(60000)
  await settled()
  assert.equal(reads.length, 2)
})
