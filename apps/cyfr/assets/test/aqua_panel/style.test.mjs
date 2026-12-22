// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What css/aqua_panel.css holds the panel to: a reading surface nothing of
// the page shows through.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import desk from "../../css/desk.js"
import {HAND_BELOW_PX} from "../../js/canvas/geometry.js"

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

test("the dock stands over Settings, and over the hand's strip, while something waits, never over the panel or New's card", () => {
  // Settings' window is 72 and the strip and the panel at most 71; the dock
  // is 66 but for the two rules that lift it.
  const lifted = [...CHROME.matchAll(/([^{}]*)\{[^{}]*z-index:\s*73[^{}]*\}/g)].map((m) => m[1].trim())
  assert.deepEqual(lifted, [
    ":root:has(#settings-overlay) .canvas-dock[data-canvas-waits]",
    ':root:has(#aqua-panel-root[data-showing="list"]):not(:has(#aqua-strip-people)) .canvas-dock[data-canvas-waits]'
  ])
  assert.match(CHROME, /@media \(width < theme\(--breakpoint-desk\)\) \{\s*:root:has\(#aqua-panel-root\[data-showing="list"\]/)
  assert.match(CHROME, /\.canvas-dock\s*\{[^}]*z-index:\s*66;/)
})

test("while the dock stands over Settings the page and its list end above it, so it covers no bar a page keeps at its foot", () => {
  assert.match(
    CHROME,
    /:root:has\(\.canvas-dock\[data-canvas-waits\]\) :is\(\.settings-page, \.settings-list\) \{ padding-bottom: var\(--canvas-foot\); \}/
  )
  // And the hand's strip, whose foot it stands over.
  assert.match(CHROME, /:root:has\(\.canvas-dock\[data-canvas-waits\]\) \.aqua-strip \{ padding-bottom: var\(--canvas-foot\); \}/)
})

test("the strip breaks no word inside itself where it says there is nothing, and puts a pressed row's words away", () => {
  assert.match(CSS, /\.aqua-strip-none \{[^}]*overflow-wrap: normal;/)
  // Icons alone leaves it 68 pixels: the line gives its sides to the words.
  assert.match(CSS, /\.aqua-strip-none \{ padding-inline: 4px; font-size: var\(--text-label\);/)
  assert.match(CSS, /:root\[data-strip-quiet\] \.aqua-strip-tip \{ visibility: hidden; \}/)
})

test("the width under which a screen is the hand's is said once, by the script, in the pixels it measures in, and the stylesheets read it", () => {
  const app = readFileSync(new URL("../../css/app.css", import.meta.url), "utf8")
  assert.match(app, /^@config "\.\/desk\.js";$/m)
  assert.equal(desk.theme.extend.screens.desk, `${HAND_BELOW_PX}px`)
  for (const [name, css] of [["app", app], ["aqua_panel", CSS], ["canvas_chrome", CHROME]]) {
    assert.doesNotMatch(css, /\b102[34](\.\d+)?px|\b64rem|--breakpoint-desk:/, name)
    assert.match(css, /theme\(--breakpoint-desk\)/, name)
  }
})

test("on the desk the strip stands above the panel beside it, over which a row's words are shown", () => {
  assert.match(CSS, /@media \(width >= theme\(--breakpoint-desk\)\) \{ \.aqua-strip \{ z-index: 71; \} \}/)
  assert.match(CSS, /\n\.aqua-panel\s*\{[^}]*z-index:\s*70;/)
})

test("in the hand the strip, the messages and the canvas are one at a time, each across the whole screen, the canvas under the panel's head", () => {
  const hand = CSS.slice(CSS.lastIndexOf("@media (width < theme(--breakpoint-desk))"))
  assert.match(
    hand,
    /#aqua-panel-root\[data-showing="thread"\] \.aqua-strip,\s*#aqua-panel-root\[data-showing="list"\] :is\(\.aqua-panel, \.aqua-afloat\) \{ display: none; \}/
  )
  // Over the canvas of the panel are seen and pressed only these.
  assert.match(hand, /\.aqua-panel\[data-side="canvas"\] \{ visibility: hidden; pointer-events: none; background: none; \}/)
  assert.match(
    hand,
    /\.aqua-panel\[data-side="canvas"\] :is\(\.aqua-panel-head, \.aqua-panel-band, #aqua-panel-notice, #shared-header\) \{\s*visibility: visible;\s*pointer-events: auto;\s*\}/
  )
  assert.match(CSS, /:is\(\.aqua-panel-unseen, \.aqua-panel\[data-side="canvas"\]\) :is\(\.aqua-panel-menu, \[phx-hook="FlashAutoHide"\]\) \{ visibility: visible; pointer-events: auto; \}/)
  // What tells two chats of one title apart is the head's on both sides.
  assert.doesNotMatch(CSS, /external-tells/)
  assert.match(hand, /\.aqua-panel\[data-side="canvas"\] :is\(#aqua-panel-tabs, \.aqua-panel-bar:not\(#aqua-panel-notice\)\) \{ display: none; \}/)
  assert.match(CSS, /width >= theme\(--breakpoint-desk\)\) \{[^}]*\.aqua-panel\[data-side="canvas"\] \{ display: none; \}/)
})

test("the band under the head has no height with nothing to say and one line of it with something; the hand's canvas gives up what the head and the band are found to take", () => {
  assert.match(CSS, /\.aqua-panel-band:has\(> \*\) \{[^}]*height: 41px;/)
  assert.doesNotMatch(CSS, /\.aqua-panel-band \{/)
  assert.match(CSS, /:root:has\(#aqua-panel-root\[data-showing\]\) \{ --hand-head: var\(--head-tall, 48px\); \}/)
  assert.match(CSS, /\.aqua-panel-needs \{[^}]*font-size: var\(--text-label\);[^}]*white-space: nowrap;/)
})

test("under an open menu and over everything else the panel lays a sheet of its own across the screen", () => {
  assert.match(
    CSS,
    /\.aqua-panel:has\(\.aqua-panel-menu:not\(\[hidden\]\)\)::before \{\s*content: "";\s*position: fixed;\s*inset: 0;\s*z-index: 2;\s*visibility: visible;\s*pointer-events: auto;\s*\}/
  )
  assert.match(CSS, /\.aqua-panel:has\(\.aqua-panel-menu:not\(\[hidden\]\)\) \{ z-index: 71; \}/)
  assert.match(CSS, /\.aqua-panel-menu \{[^}]*z-index: 3;/)
})

test("a day's month is a label's size, the smallest text there is", () => {
  assert.match(CSS, /\.aqua-strip-icon\s*\{[^}]*font-size:\s*var\(--text-label\);/)
  assert.doesNotMatch(CSS, /\.aqua-strip-icon[^{]*span[^{]*\{[^}]*font-size/)
})

test("in the hand what the strip, the messages or New's card cover is not drawn, so no key and no reader comes to it, but for the dock over the strip", () => {
  const under = CHROME.slice(CHROME.indexOf("@media (width < theme(--breakpoint-desk))"))
  assert.match(
    under,
    /:root:has\(#aqua-panel-root:is\(\[data-showing="list"\], \[data-open\]\)\) :is\(#canvas, #shell-link, #shell-picker\) \{ visibility: hidden; \}/
  )
  assert.match(
    under,
    /:root:has\(#aqua-panel-root\[data-showing="list"\]\):not\(:has\(#aqua-strip-people\)\) \.canvas-dock\[data-canvas-waits\] \{ visibility: visible; \}/
  )
  const hand = CSS.slice(CSS.lastIndexOf("@media (width < theme(--breakpoint-desk))"))
  assert.match(hand, /#aqua-panel-root:has\(\.aqua-strip-people\) \.aqua-strip \{ visibility: hidden; \}/)
})

test("a row's name ends before its numbers, which stand at the row's right end; a tab's word is never cut; no number comes to a row's edge where they stand on icons", () => {
  assert.match(CSS, /\.aqua-strip-name\s*\{[^}]*min-width:\s*0;[^}]*flex:\s*1;[^}]*text-overflow:\s*ellipsis;/)
  assert.match(CSS, /\.aqua-strip-counts\s*\{[^}]*flex:\s*none;[^}]*margin-left:\s*auto;/)
  assert.match(CSS, /\.aqua-strip-doors \.aqua-strip-name \{ flex: none; \}/)
  const [, top, bottom] = CSS.match(/\.aqua-strip-counts \{ position: absolute; inset: (\d+)px \d+px (\d+)px auto;/)
  assert.ok(top >= 1 && bottom >= 1)
})

test("a row's tip says its whole name, under the pointer wherever the strip cuts it", () => {
  assert.doesNotMatch(CSS, /\.aqua-strip-tip > b \{[^}]*display:\s*none/)
  assert.match(CSS, /\.aqua-strip-row\[data-cut\]:hover > \.aqua-strip-tip \{ display: flex; \}/)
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

test("a tag's heading takes a press as tall as a row's", () => {
  for (const [, rule] of CSS.matchAll(/\.aqua-strip-heading \{([^}]*)\}/g)) assert.doesNotMatch(rule, /\bheight:/)
})

test("where the strip is narrow a tag's heading keeps its name, cut, and its numbers have a line of their own", () => {
  const narrow = CSS.slice(CSS.indexOf("(width >= theme(--breakpoint-desk)) and (width < 1280px)"))
  assert.match(narrow, /\.aqua-strip-name \{ display: none; \}/)
  assert.match(narrow, /\.aqua-strip-heading \.aqua-strip-name \{ display: block;/)
  assert.match(narrow, /\.aqua-strip-heading \.aqua-strip-counts \{ position: relative;[^}]*flex: 0 0 100%;/)
})

test("the strip's tabs, New and its foot keep their height whatever number of threads there are, which scroll between them", () => {
  assert.match(CSS, /\.aqua-strip-start,\s*\.aqua-strip-foot\s*\{\s*flex:\s*none;\s*\}/)
  assert.match(CSS, /\.aqua-strip-doors\s*\{[^}]*\bflex:\s*none;/)
  assert.match(CSS, /#aqua-strip-threads\s*\{[^}]*min-height:\s*0;[^}]*overflow-y:\s*auto;/)
})

test("a press lands on a button, never on the drawing in it, which a redraw replaces under a held press", () => {
  const app = readFileSync(new URL("../../css/app.css", import.meta.url), "utf8")
  assert.match(app, /:is\(button, a\) :is\(svg, img\)\s*\{\s*pointer-events:\s*none;\s*\}/)
})

test("in the hand the head's name breaks between words alone, and a word longer than its line is cut with the mark", () => {
  const name = CSS.match(/\.aqua-head-name\s*\{([^}]*)\}/)
  assert.ok(name, "the hand's rule for the head's name")
  assert.match(name[1], /overflow-wrap:\s*normal;/)
  assert.match(name[1], /text-overflow:\s*ellipsis;/)
  assert.match(name[1], /-webkit-line-clamp:\s*2;/)
  assert.doesNotMatch(name[1], /overflow-wrap:\s*anywhere|word-break:\s*break-all/)
})

test("in the hand a floating line's words end at a whole line with the mark, inside the height the line is given", () => {
  const hand = CSS.slice(CSS.lastIndexOf("@media (width < theme(--breakpoint-desk))"))
  const words = hand.match(/\.aqua-afloat \.text-read \{([^}]*)\}/)
  assert.ok(words, "the hand's rule for a floating line's words")
  assert.match(words[1], /-webkit-line-clamp:\s*2;/)
  // The line's own padding, its name, the gap and two lines, in pixels.
  const given = hand.match(/#aqua-panel-afloat-writing \{ max-height: (\d+)rem;/)
  assert.ok(Number(given[1]) * 16 >= 28 + 20 + 6 + 2 * 26, `${given[1]}rem cuts the second line`)
})
