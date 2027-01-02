// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {b64, unb64} from "../src/encoding.js"
import {identifierForUserId, userId} from "../src/identity.js"
import {answer, digest, fragment, isText, parseFragment, readRequest} from "../src/sign_in.js"

const vectors = JSON.parse(readFileSync(new URL("../../../contracts/vectors/sign_in.json", import.meta.url), "utf8"))

const refusalOf = (fn) => {
  try {
    fn()
  } catch (error) {
    return error.toJSON()
  }
  return null
}

const passkeyAnswers = Object.entries(vectors.answers).filter(([, v]) => v.kind === "passkey")

describe("sign_in.json", () => {
  test("reads every request, writes it back as its fragment, and reproduces each digest", async () => {
    for (const [name, {request, digest: expected}] of Object.entries(vectors.requests)) {
      assert.equal(readRequest(request), request, name)
      assert.equal(fragment(request), vectors.fragments.requests[name], name)
      assert.deepEqual(parseFragment(vectors.fragments.requests[name]), request, name)
      assert.equal(b64(await digest(request)), expected, name)
    }
  })

  test("refuses each malformed request with its reason and field", () => {
    for (const {name, request, error, field} of vectors.request_refusals) {
      assert.deepEqual(refusalOf(() => readRequest(request)), field ? {reason: error, field} : {reason: error}, name)
    }
  })

  test("takes as text what a person who reads it sees as it is written", () => {
    for (const text of vectors.shown.shown) assert.equal(isText(text), true, JSON.stringify(text))
    for (const text of vectors.shown.not_shown) assert.equal(isText(text), false, JSON.stringify(text))
  })

  test("composes each answer the page makes from its assertion, and its fragment", async () => {
    let composed = 0
    for (const [name, v] of passkeyAnswers) {
      const {request} = vectors.requests[v.request]
      if (v.answer.challenge !== request.challenge) continue
      const assertion = {
        identifier: identifierForUserId(userId(v.answer.identifier)),
        credentialId: unb64(v.answer.credential_id, 1, 1023),
        authenticatorData: unb64(v.answer.authenticator_data, 1, 16384),
        clientData: unb64(v.answer.client_data, 1, 16384),
        signature: unb64(v.answer.signature, 1, 16384)
      }
      const made = answer(request, assertion)
      assert.deepEqual(made, v.answer, name)
      assert.equal(fragment(made), vectors.fragments.answers[name], name)
      composed++
    }
    assert.equal(composed, 24)
  })

  test("parses every answer's fragment back to the answer", () => {
    for (const [name, text] of Object.entries(vectors.fragments.answers)) {
      assert.deepEqual(parseFragment(text), vectors.answers[name].answer, name)
    }
  })

  test("refuses a fragment past the bound before decoding it, and every other spelling", () => {
    for (const {name, error, fragment: text, repeat} of vectors.fragments.parse) {
      const input = text ?? repeat.char.repeat(repeat.length)
      assert.deepEqual(refusalOf(() => parseFragment(input)), {reason: error}, name)
    }
    assert.equal(vectors.max_fragment_bytes, 32768)
  })
})
