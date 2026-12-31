// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {doneLink, grouped, noneLink, readRequest, shortCode} from "../src/native_sign_in.js"
import {fragment, parseFragment} from "../src/sign_in.js"

const vectors = JSON.parse(readFileSync(new URL("../../../contracts/vectors/native_sign_in.json", import.meta.url), "utf8"))
const [{request: good, at}] = vectors.requests

describe("native_sign_in.json", () => {
  test("reads each request the app opens the page with, and shows the name and the code that the app shows", async () => {
    for (const {why, origin, at, request, address, shown} of vectors.requests) {
      const [page, text] = address.split("#")
      assert.equal(page, `${origin}/account/device`, why)
      assert.deepEqual(parseFragment(text), request, why)
      assert.equal(fragment(request), text, why)
      const read = await readRequest(parseFragment(text), at)
      assert.deepEqual(read, {
        attempt: request.attempt,
        name: request.name,
        device: {kid: request.kid, alg: "ed25519", kind: "device", pub: request.key},
        expiresAt: request.expires_at,
        account: request.account,
        known: request.known
      })
      assert.deepEqual({name: read.name, code: grouped(shortCode(read.device.kid))}, shown, why)
    }
    for (const {kid, code, shown} of vectors.codes) assert.deepEqual([shortCode(kid), grouped(code)], [code, shown])
  })

  test("reads no request that ends later than one of the app's can", async () => {
    for (const {why, at, expires_at, read} of vectors.ends) {
      const outcome = await readRequest({...good, expires_at}, at).then(({expiresAt}) => expiresAt, ({reason}) => reason)
      assert.equal(outcome, read ? expires_at : "ends_too_late", why)
    }
    await assert.rejects(readRequest(good), {reason: "ends_too_late"}, "nor one read at no time")
  })

  test("writes the links that the app reads as done and as none", () => {
    const [done, , , none] = vectors.returns
    assert.equal(doneLink(done.reads.done, done.reads.done), done.link)
    assert.equal(noneLink(none.reads.none), none.link)
  })

  test("refuses a request whose kid or code is not its key's, and any other that is not one", async () => {
    const [, other] = vectors.codes.filter(({key}) => key !== good.key)
    const wrong = {
      v: [0, 2, "1"],
      attempt: ["", `${good.attempt}A`, good.attempt.slice(1), 7],
      key: [other.key, `${good.key}=`, ""],
      kid: [other.kid, good.kid.toUpperCase(), good.kid.slice(7)],
      code: [other.code, grouped(good.code), good.code.slice(1), good.code.toUpperCase()],
      name: [7, ...vectors.no_names.map(({name}) => name)],
      expires_at: ["1790000600000", -1, 1.5, null],
      account: ["", "alice", null],
      holder_kind: ["", "passkey", null],
      known: ["", good.code, null]
    }
    for (const [field, values] of Object.entries(wrong)) {
      for (const value of values) await assert.rejects(readRequest({...good, [field]: value}, at), {name: "Error", reason: "invalid_field"}, `${field}: ${JSON.stringify(value)}`)
      if (["account", "known"].includes(field)) continue
      const {[field]: _left, ...rest} = good
      await assert.rejects(readRequest(rest, at), {reason: "missing_field", detail: {field}})
    }
    await assert.rejects(readRequest({...good, return: "https://evil.example"}, at), {reason: "unknown_field"}, "a request names no return")
    for (const none of [null, [], "text"]) await assert.rejects(readRequest(none, at), {reason: "invalid_field"})
    for (const {why, sent} of vectors.names) assert.equal((await readRequest({...good, name: sent}, at)).name, sent, why)
  })
})
