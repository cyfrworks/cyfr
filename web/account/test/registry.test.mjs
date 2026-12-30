// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {jcs, unb64} from "../src/encoding.js"
import {ed25519Key} from "../src/identity.js"
import {REFUSALS, compose, handleAnswer, readToSign, refusal, signWith, tokensAnswer} from "../src/registry.js"

const vectors = JSON.parse(readFileSync(new URL("../../../contracts/vectors/registry_wire.json", import.meta.url), "utf8"))

describe("registry_wire.json", () => {
  test("signs each request an account's birth sends with its recovery key, byte for byte", async () => {
    for (const name of ["birth_policy_accept", "birth_handle_claim"]) {
      const {request, signer} = vectors.requests[name]
      const key = await ed25519Key(unb64(vectors.keys[signer].seed, 32))
      const unsigned = compose({
        registry: request.registry,
        operation: request.operation,
        identifier: request.identifier,
        signer: request.signer,
        nonce: unb64(request.nonce, 16),
        now: request.expires_at - 120000,
        body: request.body
      })
      const {sig: _sig, ...expected} = request
      assert.deepEqual(unsigned, expected, name)
      assert.equal(await signWith(unsigned, key), JSON.stringify(Object.fromEntries(Object.entries(request).sort())), name)
    }
  })

  test("reads every Ed25519-signed request, without its signer and sig, as one to sign", () => {
    for (const [name, {request}] of Object.entries(vectors.requests)) {
      if (typeof request.sig !== "string") continue
      const {signer: _signer, sig: _sig, ...toSign} = request
      assert.equal(readToSign(toSign), toSign, name)
    }
  })

  test("reads each handle answer for the handle and registry asked, or its refusal", () => {
    for (const {name, bytes, handle, registry, result, error} of vectors.answers) {
      assert.deepEqual(handleAnswer(bytes, handle, registry), result ? {answer: result} : {error}, name)
    }
  })

  test("reads each answer about tokens for its operation, or its refusal", () => {
    for (const {name, operation, bytes, result, error} of vectors.tokens) {
      assert.deepEqual(tokensAnswer(bytes, operation), result ? {answer: result} : {error}, name)
      if (result) assert.equal(`${jcs(result)}\n`, bytes, name)
    }
  })

  test("takes as a token's namespace what is a handle or a publisher, and nothing else", () => {
    const {signer: _signer, sig: _sig, ...toSign} = vectors.requests.tokens_mint.request
    const reads = (namespace) => {
      try {
        return Boolean(readToSign({...toSign, body: {...toSign.body, namespace}}))
      } catch (_error) {
        return false
      }
    }
    const {handles, publishers} = vectors.slugs
    for (const namespace of [...handles.valid, ...publishers.valid]) assert.equal(reads(namespace), true, namespace)
    for (const namespace of [...handles.invalid, ...publishers.invalid]) {
      const other = handles.valid.includes(namespace) || publishers.valid.includes(namespace)
      assert.equal(reads(namespace), other, namespace)
    }
  })

  test("reads each envelope to its refusal and holds the registry's whole table", () => {
    for (const {name, bytes, refusal: expected, error} of vectors.envelopes) assert.equal(refusal(bytes), expected ?? error, name)
    assert.deepEqual(REFUSALS, Object.fromEntries(vectors.codes.map(({code, refusal: name}) => [code, name])))
  })
})
