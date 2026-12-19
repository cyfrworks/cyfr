// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

import {themeColors} from "../../js/hooks/shell_page.js"

// The page's two declarations, as the document's head holds them.
function page() {
  const metas = [
    {media: "(prefers-color-scheme: light)", content: "#ffffff"},
    {media: "(prefers-color-scheme: dark)", content: "#000000"}
  ]
  return {metas, grounds: new Map(metas.map((meta) => [meta, meta.content])), shown: () => metas.map((meta) => meta.content)}
}

test("the page declares the ground of the person's own choice whatever the system shows, and the system's again when they leave it to it", () => {
  const {metas, grounds, shown} = page()
  themeColors(metas, "light", grounds)
  assert.deepEqual(shown(), ["#ffffff", "#ffffff"])
  themeColors(metas, "dark", grounds)
  assert.deepEqual(shown(), ["#000000", "#000000"])
  themeColors(metas, null, grounds)
  assert.deepEqual(shown(), ["#ffffff", "#000000"])
  themeColors(metas, "sepia", grounds)
  assert.deepEqual(shown(), ["#ffffff", "#000000"], "what is no choice leaves the system's")
})
