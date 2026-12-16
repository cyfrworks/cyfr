// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

// The shipped canvases end clear of what Prism floats over the screen's
// foot: `rule`, the selector of `css` that ends the page, keeps at every
// width at least the room `--canvas-foot` names (css/canvas_chrome.css).
export function endsClear(css, rule, times) {
  const chrome = readFileSync(new URL("../../css/canvas_chrome.css", import.meta.url), "utf8")
  const value = (name) => chrome.match(new RegExp(`^  --${name}: (.*);$`, "m"))[1]
  // The chrome's own sum: each name replaced by its value, the px added.
  const px = (text) => {
    const whole = text.replace(/var\(--([\w-]+)\)/g, (_, name) => `${px(value(name))}px`)
    return [...whole.matchAll(/(\d+)px/g)].reduce((sum, [, n]) => sum + Number(n), 0)
  }
  const foot = px(value("canvas-foot"))
  assert.ok(foot > 0)
  const bottoms = [...css.matchAll(new RegExp(`^ *${rule} \\{[^}]*?\\n *padding: \\S+ \\S+ (\\d+)px;`, "gm"))].map(([, n]) => Number(n))
  assert.equal(bottoms.length, times, `${rule} sets its end ${bottoms.length} times`)
  for (const bottom of bottoms) assert.ok(bottom >= foot, `${rule} leaves ${bottom}px of ${foot}px`)
}
