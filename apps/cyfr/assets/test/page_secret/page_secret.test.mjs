// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

const load = (copy) => import(`../../js/page_secret.js?${copy}`)

test("a page joins with one secret of its own, the same at every join", async () => {
  const {pageSecret} = await load("a")
  const {page_secret: secret} = pageSecret({})
  assert.match(secret, /^[0-9a-f]{32}$/)
  assert.deepEqual(pageSecret({}), {page_secret: secret})
})

test("it is never among what the socket's address carries", async () => {
  const {pageSecret} = await load("a")
  assert.deepEqual(pageSecret(undefined), {})
})

test("a page loaded again, or a tab duplicated, has another, and none is stored", async () => {
  const kept = []
  const storage = {getItem: () => null, setItem: (...pair) => kept.push(pair)}
  globalThis.sessionStorage = storage
  globalThis.localStorage = storage
  const [first, second] = [await load("b"), await load("c")]
  assert.notEqual(first.pageSecret({}).page_secret, second.pageSecret({}).page_secret)
  assert.deepEqual(kept, [])
})
