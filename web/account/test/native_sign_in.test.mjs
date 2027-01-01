// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {hex} from "../src/encoding.js"
import {asked, doneLink, noneLink, readRequest} from "../src/native_sign_in.js"
import {fragment, parseFragment} from "../src/sign_in.js"

const vectors = JSON.parse(readFileSync(new URL("../../../contracts/vectors/native_sign_in.json", import.meta.url), "utf8"))
const [{request: good, at}] = vectors.requests
const kidOf = (key) => vectors.keys.find((one) => one.key === key).kid

describe("native_sign_in.json", () => {
  test("reads each request the app opens the page with", async () => {
    for (const {why, origin, at, request, address, kept} of vectors.requests) {
      const [page, text] = address.split("#")
      assert.equal(page, `${origin}/account/device`, why)
      assert.deepEqual(parseFragment(text), request, why)
      assert.equal(fragment(request), text, why)
      assert.deepEqual(await readRequest(parseFragment(text), at), {
        attempt: request.attempt,
        device: {kid: kidOf(request.key), alg: "ed25519", kind: "device", pub: request.key},
        expiresAt: request.expires_at,
        account: request.account,
        known: request.known
      })
      assert.equal(kidOf(request.key), kept.kid, why)
    }
  })

  test("reads no request that ends later than one of the app's can", async () => {
    for (const {why, at, expires_at, read} of vectors.ends) {
      const outcome = await readRequest({...good, expires_at}, at).then(({expiresAt}) => expiresAt, ({reason}) => reason)
      assert.equal(outcome, read ? expires_at : "ends_too_late", why)
    }
    await assert.rejects(readRequest(good), {reason: "ends_too_late"}, "nor one read at no time")
  })

  test("asks a passkey to sign the attempt and its key, as the app checks it", async () => {
    for (const {attempt, kid, challenge} of vectors.asked) assert.equal(`sha256:${hex(await asked({attempt, device: {kid}}))}`, challenge)
  })

  test("writes the links that the app reads, with what was signed or with nobody signed in", () => {
    const [entry, proof, , none] = vectors.returns
    for (const {why, link, reads: {done: {attempt, account, ...signed}}} of [entry, proof]) assert.equal(doneLink({attempt}, signed.entry ? {account, ...signed} : signed), link, why)
    assert.equal(noneLink(none.reads.none), none.link)
  })

  test("refuses a request that is not one, and one that says more of its key", async () => {
    const wrong = {
      v: [0, 1, 3, "2"],
      attempt: ["", `${good.attempt}A`, good.attempt.slice(1), 7],
      key: [`${good.key}=`, "", null],
      expires_at: ["1790000600000", -1, 1.5, null],
      account: ["", "alice", null],
      known: ["", kidOf(good.key).slice(7), null]
    }
    for (const [field, values] of Object.entries(wrong)) {
      for (const value of values) await assert.rejects(readRequest({...good, [field]: value}, at), {name: "Error", reason: "invalid_field"}, `${field}: ${JSON.stringify(value)}`)
      if (["account", "known"].includes(field)) continue
      const {[field]: _left, ...rest} = good
      await assert.rejects(readRequest(rest, at), {reason: "missing_field", detail: {field}})
    }
    for (const more of [{return: "https://evil.example"}, {name: "Laptop"}, {code: "8e6ac8dc3d02066a"}, {kid: kidOf(good.key)}]) await assert.rejects(readRequest({...good, ...more}, at), {reason: "unknown_field"})
    for (const none of [null, [], "text"]) await assert.rejects(readRequest(none, at), {reason: "invalid_field"})
  })
})
