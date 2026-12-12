// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What css/aqua_panel.css holds the panel to: a reading surface nothing of
// the page shows through, and a phone's sheet resting where the hook's
// geometry rests it before the hook has placed it.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {REST_FLOOR} from "../../js/aqua_panel/geometry.js"

const CSS = readFileSync(new URL("../../css/aqua_panel.css", import.meta.url), "utf8")
  .replace(/\/\*[\s\S]*?\*\//g, "")

test("the panel's surface is opaque, used or not", () => {
  assert.match(CSS, /\.aqua-panel\s*\{\s*background:\s*var\(--color-surface-raised\);\s*\}/)
  // No translucent layer under what it says, and no fade while it is idle.
  assert.doesNotMatch(CSS, /\.aqua-panel(\[[^\]]*\])?::before/)
  assert.doesNotMatch(CSS, /\.aqua-panel[^{]*\{[^}]*(?<![-\w])opacity\s*:/)
  assert.doesNotMatch(CSS, /data-aqua-idle/)
})

test("a phone's sheet rests at half the screen, never under the geometry's floor", () => {
  const rests = CSS.match(/--aqua-h:\s*min\(100dvh - 3rem, max\((\d+)rem, \(100dvh - 3rem\) \* 0\.5\)\);/g)
  assert.equal(rests?.length, 2, "the panel's and its floating lines' phone rules")
  for (const rule of rests) assert.equal(Number(rule.match(/max\((\d+)rem/)[1]) * 16, REST_FLOOR)
})
