// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {createRequire} from "node:module"
import {afterEach, test} from "node:test"

import InvitationQr, {canCopyImage, side} from "../../js/hooks/invitation_qr.js"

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

// The invitation's box as the hook finds it: the QR code, and the copy
// button drawn hidden.
function box() {
  const classes = new Set(["hidden"])
  const copy = {classList: {remove: (name) => classes.delete(name)}}
  const el = {
    listeners: [],
    addEventListener(type, listener) {
      this.listeners.push([type, listener])
    },
    querySelector: (selector) => (selector === "[data-qr-copy]" ? copy : null)
  }
  return {el, classes}
}

afterEach(() => {
  delete globalThis.window
})

test("Copy QR code is shown where a picture can be copied, and stays hidden elsewhere", () => {
  for (const [win, shown] of [
    [browser(), true],
    [browser({item: false}), false]
  ]) {
    globalThis.window = win
    const {el, classes} = box()
    const hook = Object.assign(Object.create(InvitationQr), {el})
    hook.mounted()
    assert.equal(!classes.has("hidden"), shown)
    // A page drawn again keeps what the browser can do.
    classes.add("hidden")
    hook.updated()
    assert.equal(!classes.has("hidden"), shown)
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
  assert.equal(vectors.codes.length, 2)
  for (const {why, link, svg} of vectors.codes) {
    const drawn = Number(/ width="(\d+)"/.exec(svg)[1])
    const modules = Number(/viewBox="0 0 (\d+) /.exec(svg)[1])
    for (const pixels of [drawn, side(modules)]) {
      const read = jsQR(raster(svg, pixels), pixels, pixels)
      assert.equal(read?.data, link, `${why}, at ${pixels} pixels`)
    }
  }
})
