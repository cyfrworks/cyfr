// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The app's own pages in the console's look, light and dark: the token file
// cyfr starts each page's style with (internal/desktop/assets/tokens.css)
// copies the console's roles (the first @theme of apps/cyfr/assets/css/
// app.css), each a pair of a light and a dark value, so either side moved
// alone fails here; the console's core button and input draw with the
// roles alone, as the app's do; and the pages' own styles, and the window's
// ground, write no colour but the token file's.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8")
const asset = (name) => read(`../../internal/desktop/assets/${name}`)
const tokens = asset("tokens.css")

// A block's declarations, `--name: value;` each, in order.
const declared = (block) => [...block.matchAll(/(--[a-z0-9-]+)\s*:\s*([^;]+);/g)].map(([, name, value]) => [name, value.trim()])
const roots = [...tokens.matchAll(/:root\s*\{([^}]*)\}/g)].map(([, block]) => declared(block))

test("the token file's block is the console's roles, token for token, each a light and a dark value", () => {
  const theme = read("../../../cyfr/assets/css/app.css").match(/@theme\s*\{([^}]*)\}/)
  assert.ok(theme, "the console's first @theme block, its roles")
  assert.equal(roots.length, 1, "the token file's one block")
  assert.ok(roots[0].length > 0)
  assert.deepEqual(roots[0], declared(theme[1]))
  for (const [name, value] of roots[0]) assert.match(value, /^light-dark\(#[0-9a-f]{6}, #[0-9a-f]{6}\)$/, name)
  assert.match(tokens, /html\{color-scheme:light dark\}/, "the pages follow the system, and force neither")
})

test("the console's core button and input draw with the roles the token file declares, and no other colour", () => {
  const core = read("../../../cyfr/lib/prism_web/components/core_components.ex")
  // The core button's own classes and its primary and secondary variants,
  // the two the app's pages draw (button and .quiet), and the core input.
  const drawn = [
    core.match(/def button\(assigns\) do[\s\S]*?"(btn inline-flex[^"]*)"/)?.[1],
    core.match(/defp button_variant_class\("primary"\),\s*do:\s*"([^"]*)"/)?.[1],
    core.match(/defp button_variant_class\("secondary"\),\s*do:\s*"([^"]*)"/)?.[1],
    core.match(/def input\(assigns\) do[\s\S]*?"(w-full[^"]*)"/)?.[1]
  ]
  assert.ok(drawn.every(Boolean), "the core button's classes, its two variants and the core input's classes")
  const declaredNames = new Set(roots[0].map(([name]) => name))
  const colours = drawn.flatMap((classes) =>
    [...classes.matchAll(/(?:^|[\s:])(?:bg|text|border|ring|outline|placeholder)-((?:surface|accent|text|border|status|on)-[a-z]+|(?:[a-z]+-\d{2,3})|white|black)(?=[\s/]|$)/g)]
      .map(([, colour]) => `--color-${colour}`))
  assert.ok(colours.length >= 8, "the colours the core button and input name")
  for (const colour of colours) assert.ok(declaredNames.has(colour), `${colour} is a role the token file declares`)
})

// The pages' own styles and the app's window name no colour of their own:
// a hex, rgb, hsl or oklch value is the token file's alone. A CYFR's
// tile takes its hue from its address (rail.js), at the one tone the rail
// gives every CYFR. What the device's pages print (device.css, screen.css) is black on
// the paper's white.
test("the pages' own styles and the window's ground write no colour but the token file's", () => {
  const value = /#[0-9a-f]{3,8}\b|\b(?:rgba?|hsla?|oklch|lab|lch|color-mix)\(/gi
  for (const name of ["chooser.css", "rail.css", "update.css", "device.css", "screen.css"]) {
    const own = asset(name).replaceAll("hsl(var(--hue) 38% 30%)", "").replace(/@media print\{(?:[^{}]*\{[^{}]*\})*\}/, "")
    assert.deepEqual(own.match(value) ?? [], [], name)
    for (const [, used] of own.matchAll(/var\((--[a-z0-9-]+)\)/g)) {
      if (used === "--hue") continue
      assert.ok(roots.flat().some(([n]) => n === used), `${name} reads ${used}, which the token file declares`)
    }
  }
  const ground = read("../src/app.js").match(/const GROUND = \{light: "([^"]+)", dark: "([^"]+)"\}/)
  assert.ok(ground, "the window's ground, light and dark")
  assert.equal(`light-dark(${ground[1]}, ${ground[2]})`, new Map(roots[0]).get("--color-surface-base"), "the window's ground is the pages'")
})
