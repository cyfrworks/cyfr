// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {jcs, sha256, unb64} from "../src/encoding.js"
import {ed25519Key} from "../src/identity.js"
import {REFUSALS, compose, handleAnswer, isDone, refusal, sent, signWith, signingBytes, tokensAnswer} from "../src/registry.js"
import {verifyAssertion} from "../src/webauthn.js"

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

  test("composes each request about tokens as its passkey signed it, byte for byte", async () => {
    const {public: point, kid} = vectors.keys.passkey_1
    const {directory, host} = vectors.verify[0].registry
    for (const name of ["tokens_mint", "tokens_mint_publisher", "tokens_list", "tokens_revoke"]) {
      const {request} = vectors.requests[name]
      const {registry, operation, identifier, nonce, expires_at, body, sig} = request
      const unsigned = compose({registry, operation, identifier, signer: kid, nonce: unb64(nonce, 16), now: expires_at - 120000, body})
      assert.equal(sent({...unsigned, sig}), jcs(request), name)
      const proof = Object.fromEntries(Object.entries(sig).map(([part, text]) => [part, unb64(text, 1, 16384)]))
      assert.equal(await verifyAssertion(proof, unb64(point, 65), await sha256(signingBytes(request)), directory, host), "ok", name)
    }
  })

  test("reads each handle answer for the handle and registry asked, or its refusal", () => {
    for (const {name, bytes, handle, registry, result, error} of vectors.answers) {
      assert.deepEqual(handleAnswer(bytes, handle, registry), result ? {answer: result} : {error}, name)
    }
  })

  test("takes as done only what says so of the very request that was sent", () => {
    assert.ok(vectors.done.length > 10)
    for (const {name, request, bytes, error} of vectors.done) assert.equal(isDone(bytes, vectors.requests[request].request), error === undefined, name)
  })

  test("reads each answer about tokens for its operation, or its refusal", () => {
    for (const {name, operation, bytes, result, error} of vectors.tokens) {
      assert.deepEqual(tokensAnswer(bytes, operation), result ? {answer: result} : {error}, name)
      if (result) assert.equal(`${jcs(result)}\n`, bytes, name)
    }
  })

  test("takes as a token's namespace what is a handle or a publisher, and nothing else", () => {
    const {result} = vectors.tokens.find(({operation, result}) => operation === "tokens.mint" && result)
    const reads = (namespace) => Boolean(tokensAnswer(jcs({...result, namespace}), "tokens.mint").answer)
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
