// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What css/aqua_panel.css holds the panel to: a reading surface nothing of
// the page shows through.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const CSS = readFileSync(new URL("../../css/aqua_panel.css", import.meta.url), "utf8")
  .replace(/\/\*[\s\S]*?\*\//g, "")

test("the panel's surface is opaque, used or not", () => {
  assert.match(CSS, /\.aqua-panel\s*\{[^}]*\bbackground:\s*var\(--color-surface-raised\);/)
  // No translucent layer under what it says, and no fade while it is idle.
  assert.doesNotMatch(CSS, /\.aqua-panel(\[[^\]]*\])?::before/)
  assert.doesNotMatch(CSS, /\.aqua-panel[^{]*\{[^}]*(?<![-\w])opacity\s*:/)
  assert.doesNotMatch(CSS, /data-aqua-idle/)
})

const CHROME = readFileSync(new URL("../../css/canvas_chrome.css", import.meta.url), "utf8")
  .replace(/\/\*[\s\S]*?\*\//g, "")

test("the dock stands over Settings alone while something waits, never over the panel", () => {
  // Settings' window is 72 and the panel at most 71; the dock is 66 but
  // for the one rule that lifts it over Settings.
  const lifted = [...CHROME.matchAll(/([^{}]*)\{[^}]*z-index:\s*73[^}]*\}/g)].map((m) => m[1].trim())
  assert.deepEqual(lifted, [":root:has(#settings-overlay) .canvas-dock[data-canvas-waits]"])
  assert.match(CHROME, /\.canvas-dock\s*\{[^}]*z-index:\s*66;/)
})

test("while the dock stands over Settings the page and its list end above it, so it covers no bar a page keeps at its foot", () => {
  assert.match(
    CHROME,
    /:root:has\(\.canvas-dock\[data-canvas-waits\]\) :is\(\.settings-page, \.settings-list\) \{ padding-bottom: var\(--canvas-foot\); \}/
  )
  // The room the dock takes, its own height and the hand's bar among it.
  assert.match(CHROME, /--canvas-foot: calc\(var\(--strip-foot, 0px\) \+ var\(--canvas-dock-top\) \+ 8px\);/)
})

test("on the desk the strip stands above the list beside it, whose place a row's name is shown over", () => {
  assert.match(CSS, /@media \(width >= 1024px\) \{ \.aqua-strip \{ z-index: 71; \} \}/)
  assert.match(CSS, /#aqua-panel-list,\s*\.aqua-panel\s*\{[^}]*z-index:\s*70;/)
  // In the hand a list or the panel covers the strip's bar.
  assert.match(CSS, /@media \(width < 1024px\) \{[\s\S]*\.aqua-panel \{ z-index: 71;/)
})

test("a person with no athanor of their own has the door's button only while the door holds something shared", () => {
  assert.match(CSS, /#shell-door-button\[data-shared-only\]\s*\{\s*display:\s*none;\s*\}/)
  assert.match(CSS, /:root:has\(#shell-door\[data-door-shared\]\) #shell-door-button\[data-shared-only\]\s*\{\s*display:\s*flex;\s*\}/)
  // No rule hides the button of a person who has an athanor.
  assert.doesNotMatch(CSS, /#shell-door-button\s*\{[^}]*display:\s*none/)
})

test("the floating lines keep the newest in sight, in the hand as on the desk", () => {
  // The layer cuts what overflows and holds its lines to its foot, so
  // the oldest go first; no rule turns that round for a phone.
  assert.match(CSS, /\.aqua-afloat\s*\{[^}]*justify-content:\s*flex-end;[^}]*overflow:\s*hidden;/)
  assert.doesNotMatch(CSS, /\.aqua-afloat\s*\{[^}]*justify-content:\s*flex-start/)
})

test("the strip's New and its foot keep their height whatever number of threads there are, so the row the hook keeps last is whole", () => {
  assert.match(CSS, /\.aqua-strip-start,\s*\.aqua-strip-foot\s*\{\s*flex:\s*none;\s*\}/)
})

test("a press lands on a button, never on the drawing in it, which a redraw replaces under a held press", () => {
  const app = readFileSync(new URL("../../css/app.css", import.meta.url), "utf8")
  assert.match(app, /:is\(button, a\) :is\(svg, img\)\s*\{\s*pointer-events:\s*none;\s*\}/)
})
