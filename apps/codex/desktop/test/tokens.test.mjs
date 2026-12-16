// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The app's own pages in the console's look: the token file cyfr starts
// each page's style with (internal/desktop/assets/tokens.css) copies the
// console's @theme tokens (apps/cyfr/assets/css/app.css) and the Tailwind
// colours the console's core button and input draw with (core_components.ex),
// so either side moved alone fails here; and the pages' own styles, and the
// window's ground, write no colour but the token file's.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8")
const asset = (name) => read(`../../internal/desktop/assets/${name}`)
const tokens = asset("tokens.css")

// A block's declarations, `--name: value;` each, in order.
const declared = (block) => [...block.matchAll(/(--[a-z0-9-]+)\s*:\s*([^;]+);/g)].map(([, name, value]) => [name, value.trim()])
const roots = [...tokens.matchAll(/:root\s*\{([^}]*)\}/g)].map(([, block]) => declared(block))

test("the token file's first block is the console's @theme, token for token", () => {
  const theme = read("../../../cyfr/assets/css/app.css").match(/@theme\s*\{([^}]*)\}/)
  assert.ok(theme, "the console's @theme block")
  assert.equal(roots.length, 2, "the token file's two blocks")
  assert.ok(roots[0].length > 0)
  assert.deepEqual(roots[0], declared(theme[1]))
})

test("the token file's second block is the Tailwind colours the console's core button and input draw with", () => {
  const core = read("../../../cyfr/lib/prism_web/components/core_components.ex")
  // The core button's own classes and its primary and secondary variants,
  // the two the app's pages draw (button and .quiet), and the core input.
  const drawn = [
    core.match(/def button\(assigns\) do[\s\S]*?"(inline-flex[^"]*)"/)?.[1],
    core.match(/defp button_variant_class\("primary"\),\s*do: "([^"]*)"/)?.[1],
    core.match(/defp button_variant_class\("secondary"\),\s*do: "([^"]*)"/)?.[1],
    core.match(/def input\(assigns\) do[\s\S]*?"(w-full[^"]*)"/)?.[1]
  ]
  assert.ok(drawn.every(Boolean), "the core button's classes, its two variants and the core input's classes")
  const colours = new Set(drawn.flatMap((classes) =>
    [...classes.matchAll(/(?:^|[\s:])(?:bg|text|border|ring|ring-offset|placeholder)-((?:[a-z]+-\d{2,3})|white|black)(?=\s|$)/g)]
      .map(([, colour]) => `--color-${colour}`)))
  assert.deepEqual(new Set(roots[1].map(([name]) => name)), colours)
})

// The second block's values are Tailwind's own, which no file here holds:
// they are copied from the version the console builds with, and a bump of
// it is a copy again.
test("the token file's Tailwind colours are those of the Tailwind the console pins", () => {
  const pinned = read("../../../../config/config.exs").match(/config :tailwind,\s*version: "([^"]+)"/)?.[1]
  const copied = tokens.match(/as Tailwind (\S+) names and defines them/)?.[1]
  assert.ok(pinned && copied, "config/config.exs pins Tailwind, and the token file says which Tailwind it copies")
  assert.equal(copied, pinned, `config/config.exs pins Tailwind ${pinned}, and the token file copies ${copied}'s colours: copy ` +
    `the ${roots[1].length} values of its second block again from Tailwind ${pinned}'s theme, then name ${pinned} in its comment`)
})

// The pages' own styles and the app's window name no colour of their own:
// a hex, rgb, hsl or oklch value is the token file's alone. A CYFR's
// tile takes its hue from its address (rail.js), at the one tone the rail
// gives every CYFR. What the device's pages print (device.css) is black on
// the paper's white.
test("the pages' own styles and the window's ground write no colour but the token file's", () => {
  const value = /#[0-9a-f]{3,8}\b|\b(?:rgba?|hsla?|oklch|lab|lch|color-mix)\(/gi
  for (const name of ["chooser.css", "rail.css", "update.css", "device.css"]) {
    const own = asset(name).replaceAll("hsl(var(--hue) 38% 30%)", "").replace(/@media print\{(?:[^{}]*\{[^{}]*\})*\}/, "")
    assert.deepEqual(own.match(value) ?? [], [], name)
    for (const [, used] of own.matchAll(/var\((--[a-z0-9-]+)\)/g)) {
      if (used === "--hue") continue
      assert.ok(roots.flat().some(([n]) => n === used), `${name} reads ${used}, which the token file declares`)
    }
  }
  const ground = read("../src/app.js").match(/const GROUND = "([^"]+)"/)?.[1]
  assert.equal(ground, new Map(roots[0]).get("--color-surface-base"), "the window's ground is the pages'")
})
