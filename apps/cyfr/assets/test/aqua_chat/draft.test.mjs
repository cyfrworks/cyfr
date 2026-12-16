// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A composer's draft is its writer's, for one thread, and it is what the
// box holds. The panel closing removes the box, and the box mounted again
// under the same person and thread has the words back and tells the
// server of them; another person, or another thread, finds none; a send
// the server takes empties the box and so the draft, and a refused one
// keeps both. Only the browser's storage and document are stood in for.

import assert from "node:assert/strict"
import {afterEach, beforeEach, test} from "node:test"

import AquaChat from "../../js/hooks/aqua_chat.js"

const observed = new Map()

beforeEach(() => {
  globalThis.MutationObserver = class {
    constructor(heard) { this.heard = heard }
    observe(el) { observed.set(el, this.heard) }
    disconnect() {}
  }
  const kept = new Map()
  Object.defineProperty(globalThis, "sessionStorage", {
    value: {
      getItem: (key) => (kept.has(key) ? kept.get(key) : null),
      setItem: (key, value) => kept.set(key, String(value)),
      removeItem: (key) => kept.delete(key)
    },
    configurable: true
  })
  globalThis.window = new EventTarget()
  globalThis.document = {activeElement: null}
})

afterEach(() => {
  for (const name of ["sessionStorage", "window", "document", "MutationObserver"]) delete globalThis[name]
})

// The composer as LiveView mounts it, its textarea naming its writer and
// its thread: what the box says the person typed, as the server hears it,
// is `told`.
function mount(thread, author = "alice", initial = "", uploads = null) {
  const told = []
  // LiveView's upload input, when the composer is given one (`uploads`).
  const input = uploads
  const form = Object.assign(new EventTarget(), {
    querySelector: () => input,
    requestSubmit() {
      this.dispatchEvent(new Event("submit"))
    }
  })
  const el = Object.assign(new EventTarget(), {
    style: {},
    value: initial,
    disabled: false,
    dataset: {thread, author},
    focus() {},
    closest: () => null,
    form
  })
  el.addEventListener("input", () => told.push(el.value))
  const hook = Object.create(AquaChat)
  const heard = {}
  Object.assign(hook, {el, handleEvent: (name, fn) => (heard[name] = fn)})
  hook.mounted()
  const type = (words) => {
    el.value = words
    el.dispatchEvent(new Event("input", {bubbles: true}))
  }
  // The server's answer to a send: taken, it empties the box.
  const taken = () => {
    el.value = ""
    hook.updated()
  }
  return {el, hook, heard, told, type, taken}
}

test("words typed come back, and are told to the server, when the box mounts again under its thread", () => {
  const first = mount("thread-a")
  first.type("half a thought")
  first.hook.destroyed()

  const again = mount("thread-a")
  assert.equal(again.el.value, "half a thought")
  assert.deepEqual(again.told, ["half a thought"])
})

test("a send the server takes clears the draft, by Enter or by the form's own submit", () => {
  const first = mount("thread-a")
  first.type("sent at once")
  first.el.dispatchEvent(Object.assign(new Event("keydown"), {key: "Enter"}))
  first.taken()
  first.hook.destroyed()
  assert.deepEqual([mount("thread-a").el.value], [""])

  const second = mount("thread-b")
  second.type("sent by the button")
  second.el.form.dispatchEvent(new Event("submit"))
  second.taken()
  second.hook.destroyed()
  assert.deepEqual([mount("thread-b").el.value], [""])
})

test("a refused send keeps the draft: the box still holds it, and so does the box mounted again", () => {
  const pane = mount("shared")
  const words = "x".repeat(32769)
  pane.type(words)
  // The server refuses it: the box is left as it was, never re-rendered.
  pane.el.form.requestSubmit()
  assert.equal(pane.el.value.length, words.length)
  pane.hook.destroyed()
  assert.equal(mount("shared").el.value.length, words.length)
})

test("another person opening the same chat in the same tab finds no draft, and theirs is their own", () => {
  const alice = mount("shared", "alice")
  alice.type("Alice only, unsent")
  alice.hook.destroyed()

  const bob = mount("shared", "bob")
  assert.deepEqual([bob.el.value, bob.told], ["", []])
  bob.type("Bob's own")
  bob.hook.destroyed()
  assert.deepEqual(
    [mount("shared", "alice").el.value, mount("shared", "bob").el.value],
    ["Alice only, unsent", "Bob's own"]
  )
})

test("another thread's box starts empty, and a box naming no thread or no writer keeps nothing", () => {
  const first = mount("thread-a")
  first.type("for a alone")
  first.hook.destroyed()

  const other = mount("thread-b")
  assert.deepEqual([other.el.value, other.told.length], ["", 0])

  const unnamed = mount(undefined)
  unnamed.type("kept nowhere")
  unnamed.hook.destroyed()
  const nobody = mount("thread-c", null)
  nobody.type("kept nowhere either")
  nobody.hook.destroyed()
  assert.deepEqual(
    [mount(undefined).el.value, mount("thread-c", null).el.value, mount("thread-a").el.value],
    ["", "", "for a alone"]
  )
})

test("a box already holding words when it mounts keeps them, and they are its draft", () => {
  const first = mount("a")
  first.type("prior")
  first.hook.destroyed()

  const next = mount("a", "alice", "newer")
  assert.deepEqual([next.el.value, next.told], ["newer", []])
  next.hook.destroyed()
  assert.equal(mount("a").el.value, "newer")
})

test("a box whose thread changes in place keeps each thread's draft and puts back the one it now names", () => {
  const pane = mount("thread-a")
  pane.type("for a")

  // The pane opens another thread: the server empties the box.
  pane.el.dataset.thread = "thread-b"
  pane.el.value = ""
  pane.hook.updated()
  assert.equal(pane.el.value, "")
  pane.type("for b")

  pane.el.dataset.thread = "thread-a"
  pane.el.value = ""
  pane.hook.updated()
  assert.deepEqual([pane.el.value, pane.told.at(-1)], ["for a", "for a"])
  pane.hook.destroyed()
  assert.equal(mount("thread-b").el.value, "for b")
})

test("a focused box whose thread changes in place leaves its words with the thread they were typed in", () => {
  const desk = mount("workspace")
  desk.type("Keep me in Desk A")
  desk.hook.destroyed()

  // LiveView keeps a focused box's words when the pane turns to another
  // thread; the box takes that thread's draft all the same.
  const pane = mount("daily")
  pane.type("Private daily words")
  document.activeElement = pane.el
  pane.el.dataset.thread = "workspace"
  pane.hook.updated()
  assert.deepEqual([pane.el.value, pane.told.at(-1)], ["Keep me in Desk A", "Keep me in Desk A"])

  pane.type("Keep me in Desk A, revised")
  pane.el.dataset.thread = "fresh"
  pane.hook.updated()
  assert.deepEqual([pane.el.value, pane.told.at(-1)], ["", ""])
  pane.hook.destroyed()

  assert.deepEqual(
    [mount("daily").el.value, mount("workspace").el.value],
    ["Private daily words", "Keep me in Desk A, revised"]
  )
})

// The upload input as LiveView keeps it: it takes the files it has not
// numbered before, numbers them, and names those the server holds once it
// answers, which the hook's observer of it then hears, after the box's own
// redrawing.
let numbered = 0

function mountWithFiles(thread, author = "alice") {
  const held = []
  let pane
  let refs = ""
  const answer = () => {
    refs = held.map((file) => file._phxRef).join(",")
    pane.hook.updated()
    observed.get(input)()
  }
  const input = {
    getAttribute: (name) => (name === "data-phx-active-refs" ? refs : null),
    dispatchEvent(event) {
      for (const file of event.detail.files) {
        if (file._phxRef !== undefined) continue
        file._phxRef = String(numbered++)
        held.push(file)
      }
      pane?.el.form.dispatchEvent(event)
    }
  }
  pane = mount(thread, author, "", input)
  const attach = (name) => {
    input.dispatchEvent(new CustomEvent("track-uploads", {detail: {files: [new File(["words"], name)]}}))
    answer()
  }
  const remove = (name) => {
    held.splice(held.findIndex((file) => file.name === name), 1)
    answer()
  }
  // The pane turned to another thread: the server lets go of what it held.
  const turn = (to) => {
    held.splice(0)
    pane.el.dataset.thread = to
    pane.el.value = ""
    answer()
  }
  const sent = () => {
    held.splice(0)
    pane.el.value = ""
    answer()
  }
  return {...pane, attach, remove, turn, sent, names: () => held.map((file) => file.name)}
}

test("files attached and not sent come back with the words when the box mounts again, removed ones not", () => {
  const first = mountWithFiles("with-files")
  first.type("see these")
  first.attach("production.txt")
  first.attach("wrong.txt")
  first.remove("wrong.txt")
  first.hook.destroyed()

  assert.deepEqual(mountWithFiles("other").names(), [])
  assert.deepEqual(mountWithFiles("with-files", "bob").names(), [])
  const again = mountWithFiles("with-files")
  assert.deepEqual([again.el.value, again.names()], ["see these", ["production.txt"]])
})

test("a file belongs to the thread it was attached in, and goes and comes back with its words in one box", () => {
  const pane = mountWithFiles("daily")
  pane.type("for the day")
  pane.attach("daily-only.txt")
  pane.turn("workspace")
  assert.deepEqual([pane.el.value, pane.names()], ["", []])
  pane.attach("work.txt")
  pane.turn("daily")
  assert.deepEqual([pane.el.value, pane.names()], ["for the day", ["daily-only.txt"]])
  pane.hook.destroyed()
  assert.deepEqual(mountWithFiles("workspace").names(), ["work.txt"])
})

test("files sent, or removed, are let go at once, while the box still lives", () => {
  const pane = mountWithFiles("long")
  pane.attach("sent.txt")
  pane.sent()
  pane.attach("removed.txt")
  pane.remove("removed.txt")
  assert.deepEqual(mountWithFiles("long").names(), [])
})

test("a send that joined another thread takes the words and files of the one it was typed in", () => {
  const pane = mountWithFiles("yesterday")
  pane.type("sent from yesterday")
  pane.attach("sent.txt")
  pane.turn("today")
  pane.heard["aqua:sent"]({thread: "yesterday"})
  const again = mountWithFiles("yesterday")
  assert.deepEqual([again.el.value, again.names()], ["", []])
})
