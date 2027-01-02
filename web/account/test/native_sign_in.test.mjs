// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {hex} from "../src/encoding.js"
import {asked, doneLink, letInLink, noneLink, readRequest} from "../src/native_sign_in.js"
import {fragment, parseFragment} from "../src/sign_in.js"

const vectors = JSON.parse(readFileSync(new URL("../../../contracts/vectors/native_sign_in.json", import.meta.url), "utf8"))
const [{request: good, at}] = vectors.requests
const outcome = (request, now) => {
  try {
    return readRequest(request, now)
  } catch (error) {
    return error.toJSON()
  }
}

describe("native_sign_in.json", () => {
  test("reads each request the app opens the page with", () => {
    for (const {why, origin, at, request, address} of vectors.requests) {
      const [page, text] = address.split("#")
      assert.equal(page, `${origin}/account/app`, why)
      assert.deepEqual(parseFragment(text), request, why)
      assert.equal(fragment(request), text, why)
      assert.deepEqual(readRequest(parseFragment(text), at), {attempt: request.attempt, expiresAt: request.expires_at}, why)
    }
  })

  test("reads no request that ends later than one of the app's can", () => {
    for (const {why, at, expires_at, read} of vectors.ends) {
      assert.deepEqual(outcome({...good, expires_at}, at), read ? {attempt: good.attempt, expiresAt: expires_at} : {reason: "ends_too_late"}, why)
    }
    assert.deepEqual(outcome(good), {reason: "ends_too_late"}, "nor one read at no time")
  })

  test("asks a passkey to sign the attempt, as the app checks it", async () => {
    for (const {attempt, challenge} of vectors.asked) assert.equal(`sha256:${hex(await asked({attempt}))}`, challenge)
  })

  test("writes each link that the app reads", () => {
    const writes = {done: doneLink, none: (attempt) => noneLink({attempt}), let_in: letInLink}
    const written = vectors.returns.map(({why, link, reads}) => {
      const [[what, said]] = Object.entries(reads)
      assert.equal(writes[what](said), link, why)
      return what
    })
    assert.deepEqual(new Set(written), new Set(Object.keys(writes)))
  })

  test("refuses a request that is not one, and one that says more", () => {
    const wrong = {
      v: [0, 1, 2, 4, "3"],
      attempt: ["", `${good.attempt}A`, good.attempt.slice(1), 7],
      expires_at: ["1790000600000", -1, 1.5, null]
    }
    for (const [field, values] of Object.entries(wrong)) {
      for (const value of values) assert.deepEqual(outcome({...good, [field]: value}, at), {reason: "invalid_field", field}, JSON.stringify(value))
      const {[field]: _left, ...rest} = good
      assert.deepEqual(outcome(rest, at), {reason: "missing_field", field})
    }
    for (const more of [{return: "https://evil.example"}, {name: "Laptop"}, {code: "8e6ac8dc3d02066a"}, {key: good.attempt}, {account: `per_${"1".repeat(64)}`}]) assert.equal(outcome({...good, ...more}, at).reason, "unknown_field")
    for (const none of [null, [], "text"]) assert.equal(outcome(none, at).reason, "invalid_field")
  })
})
