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
  assert.match(CSS, /\.aqua-panel\s*\{\s*background:\s*var\(--color-surface-raised\);\s*\}/)
  // No translucent layer under what it says, and no fade while it is idle.
  assert.doesNotMatch(CSS, /\.aqua-panel(\[[^\]]*\])?::before/)
  assert.doesNotMatch(CSS, /\.aqua-panel[^{]*\{[^}]*(?<![-\w])opacity\s*:/)
  assert.doesNotMatch(CSS, /data-aqua-idle/)
})
