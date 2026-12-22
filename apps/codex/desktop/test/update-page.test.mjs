// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The card's page cyfr serves (internal/desktop/assets/update.js), run over
// the elements its own page has: what each kind of card draws, what its
// presses name, when it takes the keyboard, and that a line leaves by itself.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"
import vm from "node:vm"

const asset = (name) => readFileSync(new URL(`../../internal/desktop/assets/${name}`, import.meta.url), "utf8")
const script = asset("update.js")
const page = asset("update.html")

// The page as main loads it, its elements as its markup starts them; its
// reads never answer, and show is called as they would. `went` is where it
// navigated, its height given out of it (sizes), and `later` its timers.
function opened() {
  const elements = new Map(), went = [], later = [], onDocument = {}
  for (const [tag, id] of page.matchAll(/<[a-z0-9]+\b[^>]*\bid="([a-z]+)"[^>]*>/g)) {
    const listeners = {}, e = {hidden: /\shidden[\s>]/.test(tag), textContent: "", href: /href="([^"]*)"/.exec(tag)?.[1] ?? "", className: "", children: [], attributes: {},
      replaceChildren(...c) { e.children = c }, focus() { e.focused = true }, setAttribute(k, v) { e.attributes[k] = v },
      getBoundingClientRect: () => ({height: 100.2}),
      addEventListener: (type, f) => { listeners[type] = f }, fire: (type) => listeners[type]?.({})}
    elements.set(id, e)
  }
  const stored = new Map(), root = {dataset: {}}
  const document = {getElementById: (id) => elements.get(id), createElement: () => ({}), documentElement: root,
    addEventListener: (type, f) => { onDocument[type] = f }}
  const context = vm.createContext({URL, URLSearchParams, Math, JSON, document, location: {hash: "#read=r&as=foot&scheme=dark", assign: (to) => went.push(to)},
    history: {replaceState() {}}, addEventListener() {}, navigator: {clipboard: {writeText: async (text) => { context.copied = text }}},
    setTimeout: (f, ms) => later.push({f, ms}), clearTimeout: () => later.splice(0),
    sessionStorage: {getItem: (k) => stored.get(k) ?? null, setItem: (k, v) => stored.set(k, v)}, fetch: () => new Promise(() => {})})
  vm.runInContext(script, context)
  const $ = (id) => elements.get(id)
  return {show: (r) => context.show(r), $, went, later, root, context, escape: () => onDocument.keydown({key: "Escape"}),
    presses: () => went.filter((to) => !to.startsWith("/update/size")), sizes: () => went.filter((to) => to.startsWith("/update/size")),
    says: () => $("says").children.map((p) => p.textContent),
    drawn: () => ["title", "command", "yes", "copy", "no", "more", "details", "close"].filter((id) => !$(id).hidden)}
}

const control = {step: "app", label: "Update app"}

test("a line says one sentence, takes no keyboard, and leaves by itself", () => {
  const p = opened()
  assert.deepEqual({...p.root.dataset}, {as: "foot", scheme: "dark"}, "drawn as main says the rail is")
  p.show({card: {kind: "line", says: ["The app is now 0.0.2."]}, seq: 1})
  assert.deepEqual([p.$("card").hidden, p.says(), p.drawn()], [false, ["The app is now 0.0.2."], []])
  assert.deepEqual(p.sizes(), ["/update/size?height=121&at=person&keys=0"], "beside the person, no control standing")
  assert.deepEqual(p.presses(), [])
  assert.equal(p.later.length, 1)
  assert.ok(p.later[0].ms >= 5000, "long enough to read")
  p.later[0].f()
  assert.deepEqual(p.presses(), ["/update/close"])
})

test("a line nobody is there to read stays, closed by hand, and leaves by itself once somebody is", () => {
  const p = opened()
  p.show({card: {kind: "line", stays: true, says: ["The app is now 0.0.2."]}, seq: 1})
  assert.deepEqual([p.says(), p.drawn(), p.later.length], [["The app is now 0.0.2."], ["close"], 0])
  p.show({card: {kind: "line", says: ["The app is now 0.0.2."]}, seq: 2})
  assert.deepEqual([p.says(), p.drawn(), p.later.length], [["The app is now 0.0.2."], [], 1])
  p.later[0].f()
  assert.deepEqual(p.presses(), ["/update/close"])
})

test("the question says what a person must know, its yes names it by its number, and the keyboard is on Not now", () => {
  const p = opened()
  p.show({control, card: {kind: "question", title: "Update CYFR to 0.0.2?", says: ["a", "b"], details: "the whole", offer: 7}, seq: 1})
  assert.deepEqual([p.$("title").textContent, p.says(), p.drawn()], ["Update CYFR to 0.0.2?", ["a", "b"], ["title", "yes", "no", "more"]])
  assert.deepEqual([p.$("yes").textContent, p.$("yes").href, p.$("no").href, p.$("no").focused], ["Update", "/update/start?offer=7", "/update/close", true])
  assert.deepEqual(p.sizes(), ["/update/size?height=121&at=control&keys=1"])
  assert.equal(p.later.length, 0, "it waits for an answer")
  p.escape()
  assert.deepEqual(p.presses(), ["/update/close"], "Escape is Not now")
})

test("what failed is one sentence with Try again for its own step, and what the update printed is behind Details", () => {
  const p = opened()
  p.show({control, card: {kind: "failed", says: ["The download did not finish. Nothing was changed."], details: "printed", step: "app"}, seq: 1})
  assert.deepEqual([p.drawn(), p.$("yes").textContent, p.$("yes").href], [["yes", "more", "close"], "Try again", "/update/press?step=app"])
  assert.deepEqual(p.sizes(), ["/update/size?height=121&at=control&keys=0"], "it comes by itself, so it takes no keyboard")
  assert.equal(p.$("more").attributes["aria-expanded"], "false")
  p.$("more").fire("click")
  assert.deepEqual([p.$("details").hidden, p.$("details").textContent, p.$("more").attributes["aria-expanded"]], [false, "printed", "true"])
  p.$("more").fire("click")
  assert.equal(p.$("details").hidden, true)
  p.show({control, card: {kind: "failed", says: ["The newest release could not be read. Try again later."]}, seq: 2})
  assert.deepEqual(p.drawn(), ["close"], "no Try again and no Details where cyfr gives none")
})

test("a restart still wanted is one sentence with Restart, the app's own step", () => {
  const p = opened()
  p.show({control, card: {kind: "restart", says: ["Restart the app to finish the update to 0.0.2."], step: "app"}, seq: 1})
  assert.deepEqual([p.drawn(), p.$("yes").textContent, p.$("yes").href], [["yes", "close"], "Restart", "/update/press?step=app"])
  assert.deepEqual(p.sizes(), ["/update/size?height=121&at=control&keys=0"], "it comes by itself, so it takes no keyboard")
})

test("a command to run in a terminal is shown whole and copied", async () => {
  const p = opened()
  p.show({control, card: {kind: "terminal", says: ["Run this in a terminal:"], command: "cyfr update --version 0.0.2"}, seq: 1})
  assert.deepEqual([p.drawn(), p.$("command").textContent, p.$("copy").focused], [["command", "copy", "close"], "cyfr update --version 0.0.2", true])
  assert.deepEqual(p.sizes(), ["/update/size?height=121&at=control&keys=1"])
  p.$("copy").fire("click")
  await new Promise((resolve) => setImmediate(resolve))
  assert.deepEqual([p.context.copied, p.$("copy").textContent], ["cyfr update --version 0.0.2", "Copied"])
})

test("with no card nothing shows, and a line's leaving goes with it", () => {
  const p = opened()
  p.show({card: {kind: "line", says: ["The app is up to date at 0.0.2."]}, seq: 1})
  p.show({seq: 2})
  assert.deepEqual([p.$("card").hidden, p.later.length], [true, 0])
})
