// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// contracts/vectors/sign_up.json: an account is made on the page from the
// same fixed keys, numbers and times as in the native host (crates/prima), and
// what either sends is the same byte for byte.

import assert from "node:assert/strict"
import {createHash} from "node:crypto"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {passkeys} from "../src/ceremony.js"
import {b64, concat, jcs, unb64} from "../src/encoding.js"
import {challenge, kid, userId, walk} from "../src/identity.js"
import {Creation} from "../src/pages/new.js"
import {ROUTES, compose, sent, signingBytes} from "../src/registry.js"
import {verifyAssertion} from "../src/webauthn.js"

const vectors = JSON.parse(readFileSync(new URL("../../../contracts/vectors/sign_up.json", import.meta.url), "utf8"))
const {directory, name, policy_version: version, registration, requests, times} = vectors
const host = new URL(directory).hostname
const point = unb64(registration.result.pub, 65)

// What a browser answers for a P-256 key, before its point.
const SPKI = Uint8Array.from([
  0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07,
  0x03, 0x42, 0x00
])

const hashed = (entry) => `sha256:${createHash("sha256").update(entry).digest("hex")}`
const bytes = (text) => new Uint8Array(Buffer.from(text, "base64url"))

test("the page makes the account of the vectors, and sends it as they have it", async () => {
  // Each number once, in the order the page draws them.
  const drawn = [vectors.recovery.seed, registration.challenge, ...requests.map(({nonce}) => nonce)].map(bytes)
  let now = times.genesis
  const asked = []
  const credentials = {
    async create({publicKey}) {
      asked.push(publicKey)
      // The person takes their time.
      now = times.passkey
      return {
        rawId: bytes(registration.credential_id),
        response: {
          getPublicKey: () => concat(SPKI, point),
          getPublicKeyAlgorithm: () => -7,
          getAuthenticatorData: () => bytes(registration.authenticator_data)
        }
      }
    }
  }
  const posted = []
  const answers = {
    "/account/config.json": {directory, registry: directory, policy: {version, url: `${directory}/v1/legal/terms/${version}`}},
    "/directory/v1/register": {identifier: vectors.identifier, seq: 0, entry_hash: hashed(vectors.entries[0]), result: "created"},
    [`/directory/v1/${vectors.identifier}/append`]: {identifier: vectors.identifier, seq: 1, entry_hash: hashed(vectors.entries[1]), result: "accepted"},
    [`/v1/handles/${name}`]: {errors: [{code: "HANDLE_NOT_FOUND", message: "no such handle"}]},
    [ROUTES["policy.accept"]]: {accepted_at: "2026-09-21T14:13:21Z", policy_version: version},
    [ROUTES["handle.claim"]]: {handle: name, identifier: vectors.identifier}
  }
  const env = {
    origin: directory,
    now: () => now,
    random(length) {
      const next = drawn.shift()
      assert.equal(next.length, length)
      return next
    },
    passkeys: passkeys(credentials, host),
    storage: {getItem: () => null, setItem() {}, removeItem() {}},
    async fetch(url, {method, body}) {
      const path = url.slice(directory.length)
      assert.ok(Object.hasOwn(answers, path), url)
      if (method === "POST") posted.push([path, body])
      return new Response(JSON.stringify(answers[path]), {status: path.startsWith("/v1/handles/") ? 404 : 200})
    }
  }
  const creation = await Creation.open(env)
  const code = await creation.begin(await creation.check(name))
  assert.equal(code, vectors.code)
  assert.deepEqual(drawn, [])

  const [{challenge: number, rp, user}] = asked
  assert.equal(b64(number), registration.challenge)
  assert.equal(rp.id, host)
  assert.equal(b64(user.id), vectors.user_id)
  assert.equal(b64(userId(vectors.identifier)), vectors.user_id)
  assert.equal(user.name, `@${name}`)

  creation.savedCode()
  await creation.submit()
  assert.deepEqual(posted, [
    ["/directory/v1/register", vectors.entries[0]],
    [`/directory/v1/${vectors.identifier}/append`, vectors.entries[1]],
    ...requests.map(({path, bytes: whole}) => [path, whole])
  ])
})

test("the two entries are the account's log", async () => {
  const {state} = await walk(vectors.entries.map((entry) => JSON.parse(entry)))
  assert.equal(state.identifier, vectors.identifier)
  assert.equal(state.seq, 1)
  const {pub, credential_id} = registration.result
  assert.deepEqual(state.keys, [{alg: "es256", kind: "passkey", kid: await kid(point), pub, credential_id}])
})

test("whoever comes back later signs the same two by their passkey", async () => {
  const bodies = {"policy.accept": {policy_version: version}, "handle.claim": {handle: name}}
  assert.deepEqual(vectors.by_passkey.map(({operation}) => operation), Object.keys(bodies))
  for (const {operation, nonce, now, assertion, bytes: whole} of vectors.by_passkey) {
    const request = compose({
      registry: host,
      operation,
      identifier: vectors.identifier,
      signer: await kid(point),
      nonce: bytes(nonce),
      now,
      body: bodies[operation]
    })
    assert.equal(sent({...request, sig: assertion}), whole)
    const parts = Object.fromEntries(Object.entries(assertion).map(([part, text]) => [part, bytes(text)]))
    // An entry and a request are signed in one form.
    assert.deepEqual(signingBytes(request), new TextEncoder().encode(jcs(request)))
    assert.equal(await verifyAssertion(parts, point, await challenge(request), directory, host), "ok")
  }
  assert.deepEqual(requests.map(({operation, path}) => [operation, path]), Object.keys(bodies).map((operation) => [operation, ROUTES[operation]]))
})
