// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

import {themeColors} from "../../js/hooks/shell_page.js"

// The page's two declarations, as the document's head holds them.
function page() {
  const metas = [
    {media: "(prefers-color-scheme: light)", content: "#f5f5fa"},
    {media: "(prefers-color-scheme: dark)", content: "#0f0f1a"}
  ]
  return {metas, grounds: new Map(metas.map((meta) => [meta, meta.content])), shown: () => metas.map((meta) => meta.content)}
}

test("the page declares the ground of the person's own choice whatever the system shows, and the system's again when they leave it to it", () => {
  const {metas, grounds, shown} = page()
  themeColors(metas, "light", grounds)
  assert.deepEqual(shown(), ["#f5f5fa", "#f5f5fa"])
  themeColors(metas, "dark", grounds)
  assert.deepEqual(shown(), ["#0f0f1a", "#0f0f1a"])
  themeColors(metas, null, grounds)
  assert.deepEqual(shown(), ["#f5f5fa", "#0f0f1a"])
  themeColors(metas, "sepia", grounds)
  assert.deepEqual(shown(), ["#f5f5fa", "#0f0f1a"], "what is no choice leaves the system's")
})
