// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync, readdirSync} from "node:fs"
import {test} from "node:test"

test("every file of the build has the one mark in it, and none the source's", () => {
  const dist = new URL("../dist/", import.meta.url)
  const read = (name) => readFileSync(new URL(name, dist), "utf8")
  const [, mark] = read("new.html").match(/<meta name="build" content="([0-9a-f]{16})">/)
  for (const name of readdirSync(dist)) {
    assert.ok(read(name).includes(mark), name)
    assert.ok(!read(name).includes("@build"), name)
  }
  assert.ok(read("account.js").includes(`BUILD = "${mark}"`))
  assert.ok(read("sw.js").includes(`BUILD = "${mark}"`))
})
