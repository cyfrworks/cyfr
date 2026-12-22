// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {createRequire} from "node:module"
import {afterEach, test} from "node:test"

import InvitationQr, {canCopyImage, FILE_NAME, side} from "../../js/hooks/invitation_qr.js"

// A browser as `canCopyImage` reads it.
function browser({secure = true, item = true, supports, write = true} = {}) {
  const Item = item ? function ClipboardItem() {} : undefined
  if (Item && supports !== undefined) Item.supports = (type) => supports.includes(type)
  return {isSecureContext: secure, ClipboardItem: Item, navigator: {clipboard: write ? {write() {}} : {}}}
}

test("a picture is copied only where the browser can put a PNG on the clipboard", () => {
  assert.equal(canCopyImage(browser()), true, "a ClipboardItem that does not say which types it takes")
  assert.equal(canCopyImage(browser({supports: ["image/png"]})), true)
  assert.equal(canCopyImage(browser({supports: ["text/plain"]})), false, "one that takes no PNG")
  assert.equal(canCopyImage(browser({item: false})), false, "no ClipboardItem")
  assert.equal(canCopyImage(browser({write: false})), false, "a clipboard that writes no items")
  assert.equal(canCopyImage(browser({secure: false})), false, "a page that is not secure")
})

// The invitation's box as the hook finds it: a copy button for each way
// it is opened, the CYFR app's and a browser's, each drawn hidden.
function box() {
  const classes = new Set(["hidden"])
  const others = new Set(["hidden"])
  const copy = {classList: {remove: (name) => classes.delete(name)}}
  const other = {classList: {remove: (name) => others.delete(name)}}
  const el = {
    listeners: [],
    addEventListener(type, listener) {
      this.listeners.push([type, listener])
    },
    querySelectorAll: (selector) => (selector === "[data-qr-copy]" ? [copy, other] : [])
  }
  return {el, classes, others}
}

afterEach(() => {
  delete globalThis.window
})

test("a button copies or saves the code of the way it is in, or the box's one code", () => {
  const code = (name) => ({name})
  const panel = (name) => ({querySelector: (selector) => (selector === "[data-qr] svg" ? code(name) : null)})
  const browserPanel = panel("browser")
  const el = {querySelector: (selector) => (selector === "[data-qr] svg" ? code("app") : null)}
  const hook = Object.assign(Object.create(InvitationQr), {el})
  const inPanel = {closest: (selector) => (selector === "[data-qr-panel]" ? browserPanel : null)}
  const alone = {closest: () => null}
  assert.equal(hook.svg(inPanel).name, "browser")
  assert.equal(hook.svg(alone).name, "app")
})

test("Copy QR code is shown where a picture can be copied, and stays hidden elsewhere", () => {
  for (const [win, shown] of [
    [browser(), true],
    [browser({item: false}), false]
  ]) {
    globalThis.window = win
    const {el, classes, others} = box()
    const hook = Object.assign(Object.create(InvitationQr), {el})
    hook.mounted()
    assert.equal(!classes.has("hidden"), shown)
    assert.equal(!others.has("hidden"), shown)
    // A page drawn again keeps what the browser can do.
    classes.add("hidden")
    hook.updated()
    assert.equal(!classes.has("hidden"), shown)
  }
})

test("Copy QR code says on itself that the picture was copied, or that it could not be", async () => {
  const held = Object.getOwnPropertyDescriptor(globalThis, "navigator")
  for (const [write, words] of [
    [() => Promise.resolve(), "Copied"],
    [() => Promise.reject(new Error("denied")), "Could not copy"]
  ]) {
    const label = {textContent: "Copy QR code"}
    let answered
    // The answer, or a second gone without one.
    const said = new Promise((resolve) => { answered = resolve; setTimeout(resolve, 1000) })
    const copy = {
      closest: (selector) => (["[data-qr-copy]", "[data-copy]"].includes(selector) ? copy : null),
      querySelector: (selector) => (selector === "[data-copy-label]" ? label : null),
      setAttribute: () => answered(),
      removeAttribute() {}
    }
    // The item takes the picture's promise, which this browser never draws.
    globalThis.window = {
      ClipboardItem: function ClipboardItem() {},
      XMLSerializer: class { serializeToString() { return "<svg/>" } },
      Image: class {}
    }
    Object.defineProperty(globalThis, "navigator", {configurable: true, value: {clipboard: {write}}})
    const svg = {viewBox: {baseVal: {width: 21}}}
    const hook = Object.assign(Object.create(InvitationQr), {el: {querySelector: () => svg}})
    try {
      hook.clicked({target: copy})
      await said
      assert.equal(label.textContent, words)
    } finally {
      Object.defineProperty(globalThis, "navigator", held)
    }
  }
})

test("Save QR code says on itself that the download started, or that the picture could not be made", async () => {
  for (const [event, words] of [["onload", "Download started"], ["onerror", "Could not save"]]) {
    const saved = []
    const label = {textContent: "Save QR code"}
    let answered
    // The answer, or a second gone without one.
    const said = new Promise((resolve) => { answered = resolve; setTimeout(resolve, 1000) })
    const save = {
      closest: (selector) => (["[data-qr-save]", "[data-copy]"].includes(selector) ? save : null),
      querySelector: (selector) => (selector === "[data-copy-label]" ? label : null),
      setAttribute: () => answered(),
      removeAttribute() {}
    }
    const link = {click: () => saved.push(link.download)}
    const canvas = {
      getContext: () => ({fillRect() {}, drawImage() {}}),
      toBlob: (made) => made(new Blob(["png"]))
    }
    const document = {createElement: (name) => (name === "canvas" ? canvas : link)}
    // A picture that draws, or fails to, as soon as it is given its source.
    globalThis.window = {
      document,
      XMLSerializer: class { serializeToString() { return "<svg/>" } },
      Image: class { set src(_url) { this[event]() } }
    }
    globalThis.document = document
    const svg = {viewBox: {baseVal: {width: 21}}}
    const hook = Object.assign(Object.create(InvitationQr), {el: {querySelector: () => svg}})
    try {
      hook.clicked({target: save})
      await said
      assert.equal(label.textContent, words)
      assert.deepEqual(saved, words === "Download started" ? [FILE_NAME] : [])
    } finally {
      delete globalThis.document
    }
  }
})

// The vector file's codes, as the page draws them, read back by the CYFR
// app's own reader, jsQR, at the size the page draws each and at the size
// of the picture Save QR code makes: nearest-pixel sampling, as a screen
// shows a code drawn crisp.
const require = createRequire(import.meta.url)
const jsQR = require("../../../../codex/internal/desktop/assets/jsqr.js")
const vectors = JSON.parse(readFileSync(new URL("../../../../../tests/fixtures/invitation_qr.json", import.meta.url), "utf8"))

function raster(svg, pixels) {
  const modules = Number(/viewBox="0 0 (\d+) /.exec(svg)[1])
  const dark = new Set()
  for (const [, x, y, run] of svg.matchAll(/M(\d+) (\d+)h(\d+)/g)) {
    for (let i = 0; i < Number(run); i++) dark.add(`${Number(x) + i},${y}`)
  }
  const data = new Uint8ClampedArray(pixels * pixels * 4)
  for (let py = 0; py < pixels; py++) {
    for (let px = 0; px < pixels; px++) {
      const at = `${Math.floor(((px + 0.5) * modules) / pixels)},${Math.floor(((py + 0.5) * modules) / pixels)}`
      const shade = dark.has(at) ? 0 : 255
      data.set([shade, shade, shade, 255], (py * pixels + px) * 4)
    }
  }
  return data
}

test("each code of the vector file reads back as its link, at the size drawn and the size saved", () => {
  assert.equal(vectors.codes.length, 3)
  for (const {why, link, svg} of vectors.codes) {
    const drawn = Number(/ width="(\d+)"/.exec(svg)[1])
    const modules = Number(/viewBox="0 0 (\d+) /.exec(svg)[1])
    for (const pixels of [drawn, side(modules)]) {
      const read = jsQR(raster(svg, pixels), pixels, pixels)
      assert.equal(read?.data, link, `${why}, at ${pixels} pixels`)
    }
  }
})
