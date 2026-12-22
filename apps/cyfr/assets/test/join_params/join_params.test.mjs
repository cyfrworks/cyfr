// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {test} from "node:test"

import {joinParams} from "../../js/join_params.js"

globalThis.window = {location: {pathname: "/a/@someone/programs"}}
const params = joinParams("token", () => ({scheme: "dark"}))

// A page as it is drawn, with the sign-in `session` in its Set up window.
const page = (session) => ({
  querySelector: (selector) =>
    session && selector === "[data-signing-in]" ? {dataset: {signingIn: session}} : null
})

test("a page that joins again names the sign-in its window was showing", () => {
  assert.equal(params(page("trm_mine"))._signing_in, "trm_mine")
})

test("a page that shows no sign-in, and the socket's own address, name none", () => {
  for (const view of [page(null), undefined]) assert.ok(!("_signing_in" in params(view)))
})

test("every join says the page's token, its address and how it is read, and a page its secret", () => {
  const {page_secret: secret, ...said} = params(page(null))
  assert.deepEqual(said, {_csrf_token: "token", _path: "/a/@someone/programs", scheme: "dark"})
  assert.match(secret, /^[0-9a-f]{32}$/)
  assert.ok(!("page_secret" in params(undefined)))
})
