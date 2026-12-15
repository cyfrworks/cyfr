// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {passkeys} from "../../account/ceremony.js"
import {Refusal, b64, concat, jcs, sha256, unb64, utf8} from "../../account/encoding.js"
import {extend, userId, walk} from "../../account/identity.js"
import {Unreachable} from "../../account/network.js"
import {readDevice, adding} from "../../account/pages/add.js"
import {here} from "../../account/pages/common.js"
import {listing, removal, run as devicesRun} from "../../account/pages/devices.js"
import {Creation, run as createdRun} from "../../account/pages/new.js"
import {Recovery, run as recoveryRun} from "../../account/pages/recover.js"
import {describe as describeRequest, offer, readSigned, run as run_sign, sign} from "../../account/pages/sign.js"
import {digest, fragment, parseFragment} from "../../account/sign_in.js"
import {words} from "../../account/view.js"

const read = (name) => JSON.parse(readFileSync(new URL(`../../../../../tests/fixtures/${name}`, import.meta.url), "utf8"))
const signIn = read("sign_in.json")
const identity = read("identity.json")

const ORIGIN = signIn.directory
const RP_ID = new URL(ORIGIN).hostname
const DAY = 24 * 60 * 60 * 1000
const APPLE = "fbfc3007-154e-4ecc-8c0b-6e020557d7bd"
// The DER prefix of a P-256 public key's SubjectPublicKeyInfo, as a
// browser's getPublicKey() answers it before the 65-byte point.
const P256_SPKI = Uint8Array.from([
  0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07,
  0x03, 0x42, 0x00
])

// A passkey that answers with the canned assertion a vector holds, after
// checking what the page asked of it.
function cannedPasskey(vector, expect) {
  const asked = []
  return {
    asked,
    async assert(options) {
      asked.push(options)
      expect(options)
      const answer = vector.answer
      return {
        identifier: answer.identifier,
        credentialId: unb64(answer.credential_id, 1, 1023),
        authenticatorData: unb64(answer.authenticator_data, 1, 16384),
        clientData: unb64(answer.client_data, 1, 16384),
        signature: unb64(answer.signature, 1, 16384)
      }
    }
  }
}

// An authenticator holding one of the vectors' P-256 passkeys: it makes
// real assertions at ORIGIN, so the entries the pages sign verify. Its
// creation reports `aaguid` as its maker when given one.
async function authenticator(passkey, identifier, aaguid) {
  const point = unb64(passkey.public, 65)
  const key = await crypto.subtle.importKey(
    "jwk",
    {kty: "EC", crv: "P-256", d: passkey.private, x: b64(point.subarray(1, 33)), y: b64(point.subarray(33))},
    {name: "ECDSA", namedCurve: "P-256"},
    false,
    ["sign"]
  )
  const credentialId = unb64(passkey.credential_id, 1, 1023)
  const calls = []
  return {
    calls,
    identifier,
    async create(options) {
      calls.push({create: options})
      return aaguid ? {credentialId, pub: point, aaguid} : {credentialId, pub: point}
    },
    async assert({challenge, allow}) {
      calls.push({assert: {challenge, allow}})
      if (allow && !allow.some((id) => b64(id) === passkey.credential_id)) throw Object.assign(new Error("no credential"), {name: "NotAllowedError"})
      const clientData = utf8(JSON.stringify({type: "webauthn.get", challenge: b64(challenge), origin: ORIGIN, crossOrigin: false}))
      const authenticatorData = concat(await sha256(RP_ID), new Uint8Array([0x05, 0, 0, 0, 1]))
      const raw = new Uint8Array(
        await crypto.subtle.sign({name: "ECDSA", hash: "SHA-256"}, key, concat(authenticatorData, await sha256(clientData)))
      )
      return {identifier: this.identifier, credentialId, authenticatorData, clientData, signature: der(raw)}
    }
  }
}

function der(raw) {
  const integer = (bytes) => {
    let value = bytes
    while (value.length > 1 && value[0] === 0 && value[1] < 0x80) value = value.subarray(1)
    if (value[0] >= 0x80) value = concat(new Uint8Array([0]), value)
    return concat(new Uint8Array([0x02, value.length]), value)
  }
  const body = concat(integer(raw.subarray(0, 32)), integer(raw.subarray(32)))
  return concat(new Uint8Array([0x30, body.length]), body)
}

// The directory and registry at ORIGIN, in memory: every write is checked
// as cyfr.run checks it (a genesis walked, an entry extended onto the
// head), and `lose(path)` drops the answer to the next write on a path
// after applying it, as a network that fails on the way back does.
function world({policy = {version: "v1", url: `${ORIGIN}/terms`}, required = null} = {}) {
  const logs = new Map()
  const accepted = new Map()
  const handles = new Map()
  const sent = []
  const losing = new Set()
  const json = (status, body) => ({status, text: async () => (typeof body === "string" ? body : JSON.stringify(body))})
  const envelope = (status, code) => json(status, {errors: [{code, message: code}]})

  async function directoryWrite(path, body) {
    const entry = JSON.parse(body)
    if (path === "/directory/v1/register") {
      const walked = await walk([entry])
      if (walked.error) return json(422, {error: "invalid"})
      const known = logs.get(walked.state.identifier)
      if (!known) logs.set(walked.state.identifier, [entry])
      return json(200, {identifier: walked.state.identifier, seq: 0, entry_hash: walked.state.head, result: known ? "exists" : "created"})
    }
    const identifier = path.split("/")[3]
    const entries = logs.get(identifier)
    const {state} = await walk(entries)
    if (entry.seq <= state.seq && jcs(entries[entry.seq]) === jcs(entry)) return json(200, {identifier, seq: entry.seq, result: "exists", head: state.head})
    if (entry.prev !== state.head) return json(409, {error: "stale_head", head: state.head})
    try {
      await extend(state, entry)
    } catch (error) {
      return json(422, {error: "unverified", reason: error.reason})
    }
    entries.push(entry)
    return json(200, {identifier, seq: entry.seq, result: "accepted"})
  }

  async function registryWrite(path, body) {
    const request = JSON.parse(body)
    const {state} = await walk(logs.get(request.identifier))
    const pub = state.recovery[0]
    const key = await crypto.subtle.importKey("raw", unb64(pub, 32), {name: "Ed25519"}, false, ["verify"])
    const {sig, ...unsigned} = request
    if (!(await crypto.subtle.verify("Ed25519", key, unb64(sig, 64), utf8(jcs(unsigned))))) return envelope(401, "BAD_SIGNATURE")
    sent.push(request)
    if (path === "/v1/legal/accept") {
      accepted.set(request.identifier, request.body.policy_version)
      return json(200, {accepted: request.body.policy_version})
    }
    if (required.version && accepted.get(request.identifier) !== required.version) return envelope(412, "POLICY_ACCEPTANCE_REQUIRED")
    const holder = handles.get(request.body.handle)
    if (holder && holder !== request.identifier) return envelope(409, "SLUG_TAKEN")
    handles.set(request.body.handle, request.identifier)
    return json(200, {handle: request.body.handle})
  }

  required = {version: required}

  async function fetch(url, init = {}) {
    const {pathname, search} = new URL(url)
    if (pathname === "/account/config.json") return json(200, {directory: ORIGIN, registry: ORIGIN, policy})
    if (pathname.startsWith("/v1/handles/")) {
      const name = decodeURIComponent(pathname.slice("/v1/handles/".length))
      const holder = handles.get(name)
      if (!holder) return envelope(404, "HANDLE_NOT_FOUND")
      return json(200, {protocol: "cyfr-handle/v1", registry: RP_ID, handle: name, identifier: holder, directory: ORIGIN})
    }
    if (init.method === "POST") {
      const answer = pathname.startsWith("/directory/") ? await directoryWrite(pathname, init.body) : await registryWrite(pathname, init.body)
      if (losing.delete(pathname)) throw new TypeError("network")
      return answer
    }
    const identifier = pathname.split("/")[3]
    const entries = logs.get(identifier)
    if (!entries) return json(404, {error: "not_found"})
    const after = Number(new URLSearchParams(search).get("after"))
    const {state} = await walk(entries)
    return json(200, {identifier, from: after + 1, next: null, head: state.head, length: entries.length, entries: entries.slice(after + 1)})
  }

  return {fetch, logs, handles, sent, required, lose: (path) => losing.add(path)}
}

function memoryStorage() {
  const items = new Map()
  return {
    get length() {
      return items.size
    },
    key: (i) => [...items.keys()][i] ?? null,
    getItem: (key) => items.get(key) ?? null,
    setItem: (key, value) => items.set(key, String(value)),
    removeItem: (key) => items.delete(key)
  }
}

function environment(passkeys, net, {storage = memoryStorage(), now = 1790000000000} = {}) {
  const clock = {now}
  return {
    clock,
    origin: ORIGIN,
    passkeys,
    fetch: net.fetch,
    storage,
    now: () => clock.now,
    random: (size) => crypto.getRandomValues(new Uint8Array(size))
  }
}

async function accountWithPasskey(net, name = "alice", aaguid = undefined) {
  const passkey = await authenticator(identity.keys.passkey_1, null, aaguid)
  const env = environment(passkey, net)
  const creation = await Creation.open(env)
  await creation.check(name)
  const code = await creation.begin(name)
  passkey.identifier = creation.attempt.identifier
  await creation.savedCode()
  await creation.submit()
  return {env, passkey, code, identifier: creation.attempt.identifier}
}

describe("/account/sign", () => {
  const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms

  test("answers a sign-in and a confirmation at their return, the passkey asked over the digest at this host", async () => {
    for (const [name, answerName] of [["sign_in", "passkey_sign_in"], ["confirm", "passkey_confirm"]]) {
      const {request, digest} = signIn.requests[name]
      const passkey = cannedPasskey(signIn.answers[answerName], (options) => {
        assert.equal(b64(options.challenge), digest, name)
        assert.equal(options.allow, undefined, name)
      })
      const read = readSigned(signIn.fragments.requests[name], now)
      assert.deepEqual(read, request)
      const url = await sign(read, {passkeys: passkey})
      assert.equal(url, `${request.return}#${signIn.fragments.answers[answerName]}`, name)
    }
  })

  test("signs a registry request with the account's one passkey, its kid the signer", async () => {
    const net = world()
    net.logs.set(signIn.identity.identifiers.alice, signIn.identity.entries)
    const vector = signIn.answers.passkey_registry
    const passkey = cannedPasskey(vector, (options) => {
      assert.equal(b64(options.challenge), vector.digest)
      assert.deepEqual(options.allow.map(b64), [signIn.keys.passkey_1.credential_id])
    })
    const {request} = signIn.requests.registry
    const url = await sign(request, {passkeys: passkey, origin: ORIGIN, fetch: net.fetch})
    assert.equal(url, `${request.return}#${signIn.fragments.answers.passkey_registry}`)
    assert.equal(passkey.asked.length, 1)
    assert.equal(describeRequest(request), "Claim the name @alice at cyfr.run")
  })

  test("with several passkeys listed, asks the person to pick one, then signs as that passkey", async () => {
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const second = await authenticator(identity.keys.passkey_2, identifier)
    const recovery = await Recovery.open({...env, passkeys: second}, await here(env), code)
    await recovery.addPasskey("alice")

    const registryRequest = {...signIn.requests.registry.request.registry_request, identifier}
    const request = {...signIn.requests.registry.request, registry_request: registryRequest}
    second.calls.length = 0
    const url = await sign(request, {...env, passkeys: second})
    const listedIds = [identity.keys.passkey_1.credential_id, identity.keys.passkey_2.credential_id]
    assert.deepEqual(second.calls[0].assert.allow.map(b64), listedIds, "the pick is among the account's passkeys")
    assert.deepEqual(second.calls[1].assert.allow.map(b64), [identity.keys.passkey_2.credential_id])
    const made = parseFragment(url.split("#")[1])
    assert.equal(made.signer, identity.keys.passkey_2.kid)
    assert.equal(b64(second.calls[1].assert.challenge), b64(await digest(request, made.signer)))
  })

  test("refuses a request at its expiry, and takes one the millisecond before", () => {
    const {request} = signIn.requests.sign_in
    assert.throws(() => readSigned(fragment(request), request.expires_at), {reason: "expired"})
    assert.deepEqual(readSigned(fragment(request), request.expires_at - 1), request)
  })

  test("refuses a fragment past the bound before reading it", () => {
    assert.throws(() => readSigned("A".repeat(signIn.max_fragment_bytes + 1), now), {reason: "too_large"})
  })

  test("says what is signed, naming no account", () => {
    assert.equal(describeRequest(signIn.requests.sign_in.request), "Sign in to https://alice.example")
    assert.equal(describeRequest(signIn.requests.confirm.request), "Confirm a change to your CYFR")
  })
})

describe("/account/new", () => {
  test("registers the genesis, appends the passkey, accepts the policy, then claims the name", async () => {
    const net = world()
    const {identifier, code} = await accountWithPasskey(net)
    const {state} = await walk(net.logs.get(identifier))
    assert.equal(state.keys.length, 1)
    assert.equal(state.keys[0].credential_id, identity.keys.passkey_1.credential_id)
    assert.deepEqual(
      net.sent.map((request) => request.operation),
      ["policy.accept", "handle.claim"]
    )
    assert.equal(net.handles.get("alice"), identifier)
    assert.match(code, /^CYFR(-[0-9A-HJKMNP-TV-Z]{8}){14}$/)
  })

  test("sends no policy acceptance before the claim when the registry names no policy", async () => {
    const net = world({policy: null})
    const {identifier} = await accountWithPasskey(net)
    assert.deepEqual(
      net.sent.map((request) => request.operation),
      ["handle.claim"]
    )
    assert.equal(net.handles.get("alice"), identifier)
  })

  test("names the passkey's maker on its add_key when its creation reported one, and nothing when it did not", async () => {
    const net = world()
    const {identifier} = await accountWithPasskey(net, "alice", APPLE)
    assert.equal(net.logs.get(identifier)[1].aaguid, APPLE)

    const plain = world()
    const made = await accountWithPasskey(plain)
    assert.equal(Object.hasOwn(plain.logs.get(made.identifier)[1], "aaguid"), false)
  })

  test("creates the passkey for the account's digest bytes, named by its name", async () => {
    const net = world()
    const {passkey, identifier} = await accountWithPasskey(net)
    const {create} = passkey.calls.find((call) => call.create)
    assert.equal(create.name, "@alice")
    assert.equal("per_" + Buffer.from(create.userId).toString("hex"), identifier)
  })

  test("resends the same register and append after a lost response, and the directory's exists is success", async () => {
    for (const path of ["/directory/v1/register", "append"]) {
      const net = world()
      const passkey = await authenticator(identity.keys.passkey_1, null)
      const env = environment(passkey, net)
      const creation = await Creation.open(env)
      await creation.begin("alice")
      await creation.savedCode()
      net.lose(path === "append" ? `/directory/v1/${creation.attempt.identifier}/append` : path)
      await assert.rejects(creation.submit(), Unreachable)
      await creation.submit()
      assert.equal(net.logs.get(creation.attempt.identifier).length, 2, path)
      assert.equal(net.handles.get("alice"), creation.attempt.identifier, path)
    }
  })

  test("reconciles a claim whose response was lost by reading the name, and claims once", async () => {
    const net = world()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const creation = await Creation.open(environment(passkey, net))
    await creation.begin("alice")
    await creation.savedCode()
    net.lose("/v1/namespaces/personal/claim")
    await assert.rejects(creation.submit(), Unreachable)
    await creation.submit()
    assert.equal(net.sent.filter((request) => request.operation === "handle.claim").length, 1)
    assert.equal(net.handles.get("alice"), creation.attempt.identifier)
  })

  test("asks for another name when the name was taken meanwhile, and claims it with a fresh signature", async () => {
    const net = world()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const creation = await Creation.open(environment(passkey, net))
    await creation.check("alice")
    await creation.begin("alice")
    await creation.savedCode()
    net.handles.set("alice", "per_" + "0".repeat(64))
    await assert.rejects(creation.submit(), {reason: "name_taken"})
    assert.equal(net.logs.get(creation.attempt.identifier).length, 2, "the account is made whatever its name")
    await assert.rejects(creation.check("alice"), {reason: "name_taken"})
    creation.rename("alice2")
    await creation.submit()
    assert.equal(net.handles.get("alice2"), creation.attempt.identifier)
  })

  test("resumes in a new tab from the attempt this browser kept, once the person types the code", async () => {
    const net = world()
    const storage = memoryStorage()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const first = await Creation.open(environment(passkey, net, {storage}))
    const code = await first.begin("alice")
    await first.savedCode()
    net.lose("/directory/v1/register")
    await assert.rejects(first.submit(), Unreachable)

    const env = environment(passkey, net, {storage})
    const second = await Creation.open(env)
    const [kept] = second.attempts.list()
    assert.equal(kept.identifier, first.attempt.identifier)
    assert.equal(JSON.stringify(kept).includes(code), false, "the code is never stored")
    const other = await accountWithPasskey(world(), "bob")
    await assert.rejects(second.resume(kept, other.code), {reason: "other_code"})
    await assert.rejects(second.resume(kept, code.slice(0, -1) + (code.endsWith("0") ? "1" : "0")), {reason: "typo"})
    await second.resume(kept, code.toLowerCase().replaceAll("-", " "))
    await second.submit()
    assert.equal(net.handles.get("alice"), kept.identifier)
    assert.deepEqual(second.attempts.list(), [], "the attempt is removed once done")
  })

  test("drops an attempt after 24 hours", async () => {
    const net = world()
    const storage = memoryStorage()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const env = environment(passkey, net, {storage})
    const creation = await Creation.open(env)
    await creation.begin("alice")
    await creation.savedCode()
    env.clock.now += DAY - 1
    assert.equal(creation.attempts.list().length, 1)
    env.clock.now += 1
    assert.equal(creation.attempts.list().length, 0)
  })

  test("makes the passkey before the code is shown, and sends and keeps nothing until I saved it", async () => {
    const net = world()
    const storage = memoryStorage()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const creation = await Creation.open(environment(passkey, net, {storage}))
    const code = await creation.begin("alice")
    assert.match(code, /^CYFR(-[0-9A-HJKMNP-TV-Z]{8}){14}$/)
    assert.equal(passkey.calls.filter((call) => call.create).length, 1)
    assert.equal(creation.attempt.step, "register")
    assert.equal(net.logs.size, 0)
    assert.equal(net.sent.length, 0)
    assert.equal(storage.length, 0)
    creation.savedCode()
    assert.equal(storage.length, 1)
    assert.equal(net.logs.size, 0)
  })

  test("reads the passkey's maker from its authenticator data, and none from zeros or a browser that cannot say", async () => {
    const point = unb64(identity.keys.passkey_1.public, 65)
    const credentialId = new Uint8Array(16).fill(7)
    const made = (aaguid, withData = true) => ({
      async create() {
        const authenticatorData = concat(await sha256(RP_ID), new Uint8Array([0x45, 0, 0, 0, 0]), aaguid, new Uint8Array([0, 16]), credentialId)
        const response = {getPublicKey: () => concat(P256_SPKI, point).buffer, getPublicKeyAlgorithm: () => -7}
        if (withData) response.getAuthenticatorData = () => authenticatorData.buffer
        return {rawId: credentialId.buffer, response}
      }
    })
    const create = (credentials) => passkeys(credentials, RP_ID).create({userId: new Uint8Array(32), name: "@alice", challenge: new Uint8Array(32)})
    const apple = Uint8Array.from(Buffer.from(APPLE.replaceAll("-", ""), "hex"))

    assert.equal((await create(made(apple))).aaguid, APPLE)
    assert.equal((await create(made(new Uint8Array(16)))).aaguid, undefined)
    assert.equal((await create(made(apple, false))).aaguid, undefined)
    assert.deepEqual((await create(made(apple))).pub, point)
  })

  test("a browser that withholds the passkey's key is refused before the code, and nothing is kept", async () => {
    const credentials = {
      async create() {
        return {rawId: new Uint8Array(16), response: {getPublicKey: () => null, getPublicKeyAlgorithm: () => -7}}
      }
    }
    await assert.rejects(passkeys(credentials, RP_ID).create({userId: new Uint8Array(32), name: "@alice", challenge: new Uint8Array(32)}), {reason: "no_public_key"})

    const net = world()
    const storage = memoryStorage()
    const creation = await Creation.open(environment(passkeys(credentials, RP_ID), net, {storage}))
    await assert.rejects(creation.begin("alice"), {reason: "no_public_key"})
    assert.equal(creation.attempt, null)
    assert.equal(net.logs.size, 0)
    assert.equal(storage.length, 0)
    assert.notEqual(words(new Refusal("no_public_key")), words(new Error("other")))
    assert.notEqual(words(new Refusal("rate_limited")), words(new Error("other")))
  })
})

describe("/account/add and /account/devices", () => {
  test("adds the device a link names with two ceremonies, the second restricted to the passkey", async () => {
    const net = world()
    const {env, passkey, identifier} = await accountWithPasskey(net)
    const device = identity.keys.device_1
    const params = new URLSearchParams({key: device.public, alg: "ed25519", kind: "device", code: device.kid.slice(7, 23)})
    const key = await readDevice(params)
    const flow = adding(env, await here(env), key)
    passkey.calls.length = 0
    assert.equal(await flow.sign(), "signed")
    assert.equal(passkey.calls[0].assert.allow, undefined)
    assert.deepEqual(passkey.calls[1].assert.allow.map(b64), [identity.keys.passkey_1.credential_id])
    net.lose(`/directory/v1/${identifier}/append`)
    await assert.rejects(flow.send(), Unreachable)
    await flow.send()
    const {state} = await walk(net.logs.get(identifier))
    assert.deepEqual(state.keys[1], {kid: device.kid, alg: "ed25519", kind: "device", pub: device.public})
    assert.equal(await adding(env, await here(env), key).sign(), "listed")
  })

  test("another device's link opened in the same tab shows that device's code, and the last one's is gone", async () => {
    const net = world()
    const link = ({public: key, kid}) => `#${new URLSearchParams({key, alg: "ed25519", kind: "device", code: kid.slice(7, 23)})}`
    const [first, second] = [identity.keys.device_1, identity.keys.device_2]
    const heard = {}
    let doc
    let loads = 0
    // The tab: each load is the page's HTML and its script anew, over the
    // address as it is then.
    const load = async () => {
      doc = Object.assign(documentFor("add"), {body: {dataset: {page: "add"}, hidden: false}})
      globalThis.document = doc
      await import(`../../account/main.js?load=${++loads}`)
      await new Promise((resolve) => setTimeout(resolve, 20)) // sleep-ok: the page's read of its configuration
    }
    const location = {origin: ORIGIN, hostname: RP_ID, hash: link(first), reload: () => (location.reloading = load())}
    globalThis.window = {location, localStorage: memoryStorage(), fetch: net.fetch, addEventListener: (type, then) => (heard[type] = then)}
    try {
      await load()
      assert.equal(doc.getElementById("device-code").textContent, first.kid.slice(7, 23))
      const before = doc
      location.hash = link(second)
      heard.hashchange?.()
      assert.equal(before.body.hidden, true, "the last device's code is out of sight at once")
      await location.reloading
      assert.equal(doc.getElementById("device-code").textContent, second.kid.slice(7, 23))
      assert.deepEqual([doc.getElementById("ask").hidden, doc.getElementById("added").hidden], [false, true])
    } finally {
      delete globalThis.window
      delete globalThis.document
    }
  })

  test("refuses a link whose code is not its key's, or that names another kind", async () => {
    const device = identity.keys.device_1
    const good = {key: device.public, alg: "ed25519", kind: "device", code: device.kid.slice(7, 23)}
    for (const bad of [{code: "0000000000000000"}, {alg: "es256"}, {kind: "passkey"}, {key: device.public + "A"}]) {
      await assert.rejects(readDevice(new URLSearchParams({...good, ...bad})), {reason: "bad_link"}, JSON.stringify(bad))
    }
  })

  test("lists the keys by kind and short code and removes another key with the passkey", async () => {
    const net = world()
    const {env, identifier} = await accountWithPasskey(net)
    const device = identity.keys.device_1
    const flow = adding(env, await here(env), await readDevice(new URLSearchParams({key: device.public, alg: "ed25519", kind: "device", code: device.kid.slice(7, 23)})))
    await flow.sign()
    await flow.send()

    const place = await here(env)
    const {namedByPasskey} = await import("../../account/pages/common.js")
    const session = await namedByPasskey(env, place.directory)
    assert.deepEqual(
      listing(session).map(({kind, code, current}) => ({kind, code, current})),
      [
        {kind: "passkey", code: identity.keys.passkey_1.kid.slice(7, 23), current: true},
        {kind: "device", code: device.kid.slice(7, 23), current: false}
      ]
    )
    await place.directory.append(identifier, await removal(env, session, device.kid))
    const {state} = await walk(net.logs.get(identifier))
    assert.deepEqual(state.keys.map((key) => key.kind), ["passkey"])
  })
})

// The passkey held (passkey_1, the account's) answering every assertion,
// and a second (passkey_2, made by APPLE) every creation, as a browser
// that makes a new passkey and is then asked to sign with the old. With
// `holding`, the creation is asked of the authenticator that holds
// passkey_1: it refuses with InvalidStateError when the creation excludes
// passkey_1, as WebAuthn's authenticatorMakeCredential does.
async function holdingAndMaking(identifier, {holding = false} = {}) {
  const held = await authenticator(identity.keys.passkey_1, identifier)
  const made = await authenticator(identity.keys.passkey_2, identifier, APPLE)
  const calls = []
  return {
    calls,
    async create(options) {
      calls.push({create: options})
      if (holding && (options.exclude ?? []).some((id) => b64(id) === identity.keys.passkey_1.credential_id)) {
        throw Object.assign(new Error("excluded"), {name: "InvalidStateError"})
      }
      return made.create(options)
    },
    async assert(options) {
      calls.push({assert: options})
      return held.assert(options)
    }
  }
}

// `env` whose appends are recorded in `posts`, by their bodies; `lose()`
// makes the next append fail on the network before it reaches the
// account service, and `wire.before`, when set, runs before the next one.
function recordingPosts(env) {
  const original = env.fetch
  const wire = {posts: [], losing: false, garbling: false, before: null}
  env.fetch = async (url, init) => {
    if (init?.method === "POST") {
      wire.posts.push(init.body)
      const before = wire.before
      wire.before = null
      if (before) await before()
      if (wire.losing) {
        wire.losing = false
        throw new TypeError("network")
      }
      if (wire.garbling) {
        wire.garbling = false
        await original(url, init)
        return {status: 200, text: async () => ""}
      }
    }
    return original(url, init)
  }
  return Object.assign(env, {wire, lose: () => (wire.losing = true), garble: () => (wire.garbling = true)})
}

// A P-256 passkey of the vectors' shape, made for the test: a third one
// beside passkey_1 and passkey_2.
async function generatedPasskey() {
  const pair = await crypto.subtle.generateKey({name: "ECDSA", namedCurve: "P-256"}, true, ["sign"])
  const jwk = await crypto.subtle.exportKey("jwk", pair.privateKey)
  const point = concat(new Uint8Array([4]), unb64(jwk.x, 32), unb64(jwk.y, 32))
  return {public: b64(point), private: jwk.d, credential_id: b64(crypto.getRandomValues(new Uint8Array(16))), kid: "sha256:" + Buffer.from(await sha256(point)).toString("hex")}
}

// device_1 added to the account with its passkey, as /account/add does.
async function withDevice(env) {
  const device = identity.keys.device_1
  const flow = adding(env, await here(env), await readDevice(new URLSearchParams({key: device.public, alg: "ed25519", kind: "device", code: device.kid.slice(7, 23)})))
  await flow.sign()
  await flow.send()
}

describe("/account/devices adds a passkey", () => {
  const opened = async (net, {wrap = (env) => env, holding = false, before = async () => {}} = {}) => {
    const account = await accountWithPasskey(net)
    await before(account)
    const browser = await holdingAndMaking(account.identifier, {holding})
    const env = recordingPosts(wrap({...account.env, passkeys: browser}))
    const doc = documentFor("devices")
    await devicesRun(doc, env)
    await doc.getElementById("open").click()
    browser.calls.length = 0
    const press = async (name) => {
      doc.getElementById("passkey-name").value = name
      await doc.getElementById("add-passkey").click()
    }
    // Remove on the row naming `kid`, then its own Remove.
    const removeRow = async (kid) => {
      const row = doc.getElementById("keys").children.find((li) => li.children[0].textContent.includes(kid.slice(7, 23)))
      row.children[1].click()
      await row.children[2].click()
    }
    return {...account, passkeyEnv: account.env, env, browser, doc, press, removeRow, error: () => doc.getElementById("list-error").textContent}
  }
  const ceremonies = (browser) => browser.calls.map((call) => Object.keys(call)[0])
  const KEPT = "Add a passkey with @alice tries the same addition again. It makes no new passkey."
  const NOT_ADDED =
    "A new passkey was made on your device but was not added to your account, so it signs in nowhere. Press Add a passkey to try again, or delete that passkey from your device."

  test("the passkey in use signs the add_key of a new passkey labelled with the account's name, and the list shows it", async () => {
    const net = world()
    const {browser, doc, identifier, env, press, error} = await opened(net)
    assert.equal(doc.getElementById("list").hidden, false)
    await press(" Alice ")
    assert.equal(error(), "")

    const [create, sign] = browser.calls
    assert.deepEqual(create.create.userId, userId(identifier))
    assert.equal(create.create.name, "@alice")
    assert.deepEqual(sign.assert.allow.map(b64), [identity.keys.passkey_1.credential_id])
    assert.deepEqual(ceremonies(browser), ["create", "assert"])

    const log = net.logs.get(identifier)
    const added = log.at(-1)
    assert.deepEqual(env.wire.posts, [jcs(added)])
    assert.equal(added.kind, "add_key")
    assert.equal(added.signer, identity.keys.passkey_1.kid)
    assert.equal(added.key.kid, identity.keys.passkey_2.kid)
    assert.equal(added.aaguid, APPLE)
    assert.equal(typeof added.sig, "object")
    assert.ok((await walk(log)).state, "the log walks with the passkey's signature")

    const rows = doc.getElementById("keys").children.map((row) => row.children[0].textContent)
    assert.equal(rows.length, 2)
    assert.match(rows[0], new RegExp(`^Passkey ${identity.keys.passkey_1.kid.slice(7, 23)} \\(the passkey in use\\)`))
    assert.match(rows[1], new RegExp(`^Passkey ${identity.keys.passkey_2.kid.slice(7, 23)},`))
    assert.equal(doc.getElementById("passkey-name").value, "")
    assert.equal(doc.getElementById("add-note").hidden, true)
  })

  test("another account's name, or none, is refused before any ceremony, and nothing is sent", async () => {
    const net = world()
    const {browser, env, press, error} = await opened(net)
    net.handles.set("bob", "per_" + "1".repeat(64))
    await press("bob")
    assert.equal(error(), "That name is not this account's. Type your account's own name.")
    await press("")
    assert.match(error(), /^A name is 1 to 39/)
    assert.deepEqual(browser.calls, [])
    assert.deepEqual(env.wire.posts, [])
  })

  test("a cancelled creation says the passkey was not used, a cancelled confirmation says a passkey was made and not added, and neither sends anything", async () => {
    const net = world()
    const refused = () => Object.assign(new Error("not allowed"), {name: "NotAllowedError"})
    const {browser, env, press, error, doc} = await opened(net)
    const {create, assert: sign} = browser
    browser.create = async (options) => {
      browser.calls.push({create: options})
      throw refused()
    }
    await press("alice")
    assert.equal(error(), "The passkey was not used. Try again when you are ready.")
    assert.deepEqual(ceremonies(browser), ["create"])

    browser.create = create
    browser.assert = async (options) => {
      browser.calls.push({assert: options})
      throw refused()
    }
    browser.calls.length = 0
    await press("alice")
    assert.equal(error(), NOT_ADDED)
    assert.deepEqual(ceremonies(browser), ["create", "assert"])
    assert.deepEqual(env.wire.posts, [])
    assert.equal(doc.getElementById("add-note").hidden, true, "nothing is kept from it")

    browser.assert = sign
    browser.calls.length = 0
    await press("alice")
    assert.deepEqual(ceremonies(browser), ["create", "assert"])
    assert.equal(env.wire.posts.length, 1)
    assert.equal(error(), "")
  })

  test("after a lost append, another name or none sends nothing, and the name it was made for sends the same bytes once more with no ceremony", async () => {
    const net = world()
    const {browser, env, press, error, doc, identifier} = await opened(net)
    net.handles.set("bob", "per_" + "1".repeat(64))
    env.lose()
    await press("alice")
    assert.match(error(), /could not be reached/)
    assert.equal(env.wire.posts.length, 1)
    const kept = KEPT
    assert.equal(doc.getElementById("add-note").textContent, kept)
    assert.equal(doc.getElementById("add-note").hidden, false)
    browser.calls.length = 0

    await press("bob")
    assert.equal(error(), "That name is not this account's. Type your account's own name.")
    await press("")
    assert.match(error(), /^A name is 1 to 39/)
    assert.equal(env.wire.posts.length, 1, "nothing sent for another name or none")
    assert.equal(doc.getElementById("add-note").textContent, kept)

    await press("Alice")
    assert.equal(error(), "")
    assert.deepEqual(browser.calls, [], "no new ceremony")
    assert.equal(env.wire.posts.length, 2)
    assert.equal(env.wire.posts[1], env.wire.posts[0], "the same bytes")
    assert.equal(net.logs.get(identifier).at(-1).key.kid, identity.keys.passkey_2.kid)
    assert.equal(doc.getElementById("add-note").hidden, true)
    assert.equal(doc.getElementById("keys").children.length, 2)
  })

  test("an addition the account service refuses is dropped: the next press makes a new one on the log as it now is", async () => {
    const net = world()
    const account = await opened(net)
    const {browser, env, press, error, doc, identifier} = account
    // Between the page's read and its append, a device is added elsewhere.
    const device = identity.keys.device_1
    env.wire.before = async () => {
      const flow = adding(account.passkeyEnv, await here(account.passkeyEnv), await readDevice(new URLSearchParams({key: device.public, alg: "ed25519", kind: "device", code: device.kid.slice(7, 23)})))
      await flow.sign()
      await flow.send()
    }
    await press("alice")
    assert.equal(error(), "Your account changed while this page was open. Start again.")
    assert.equal(env.wire.posts.length, 1)
    const refusedBody = env.wire.posts[0]
    assert.equal(net.logs.get(identifier).length, 3, "only the device landed")
    assert.equal(doc.getElementById("add-note").hidden, true, "nothing is kept")

    browser.calls.length = 0
    await press("alice")
    assert.equal(error(), "")
    assert.equal(env.wire.posts.filter((body) => body === refusedBody).length, 1, "the refused bytes are not sent again")
    assert.deepEqual(ceremonies(browser), ["create", "assert"], "a new addition")
    assert.equal(env.wire.posts.length, 2)
    const log = net.logs.get(identifier)
    assert.equal(log.length, 4)
    assert.equal(log.at(-1).prev, (await walk(log.slice(0, -1))).state.head, "made on the head as it now is")
    assert.equal(doc.getElementById("keys").children.length, 3)
  })

  test("an addition whose log read failed is found landed on the next press: nothing is sent again and no ceremony asked", async () => {
    const net = world()
    const {browser, env, press, error, doc, identifier} = await opened(net, {wrap: failingReadAfterWrite})
    await press("alice")
    assert.match(error(), /could not be reached/)
    assert.equal(env.wire.posts.length, 1)
    const prompts = browser.calls.length
    await press("alice")
    assert.equal(error(), "")
    assert.equal(browser.calls.length, prompts)
    assert.equal(env.wire.posts.length, 1)
    assert.equal(doc.getElementById("keys").children.length, 2)
    assert.equal(net.logs.get(identifier).at(-1).key.kid, identity.keys.passkey_2.kid)
  })

  test("the creation excludes every passkey the account lists, and the authenticator that holds the one in use refuses it in words", async () => {
    const net = world()
    const third = await generatedPasskey()
    const {browser, env, press, error} = await opened(net, {
      holding: true,
      before: async ({env, code, identifier}) => {
        await withDevice(env)
        const recovery = await Recovery.open({...env, passkeys: await authenticator(third, identifier)}, await here(env), code)
        await recovery.addPasskey("alice")
      }
    })
    await press("alice")
    assert.equal(error(), "This device or password manager already holds a passkey for this account. Make the new passkey on another one.")
    assert.deepEqual(ceremonies(browser), ["create"])
    assert.deepEqual(browser.calls[0].create.exclude.map(b64), [identity.keys.passkey_1.credential_id, third.credential_id], "exactly the passkeys, no device")
    assert.deepEqual(env.wire.posts, [])
  })

  test("a creation's excluded passkeys reach the browser as excludeCredentials", async () => {
    const asked = []
    const credentials = {
      async create({publicKey}) {
        asked.push(publicKey)
        throw Object.assign(new Error("excluded"), {name: "InvalidStateError"})
      }
    }
    const id = new Uint8Array(16).fill(3)
    const create = (exclude) => passkeys(credentials, RP_ID).create({userId: new Uint8Array(32), name: "@alice", challenge: new Uint8Array(32), exclude})
    await assert.rejects(create([id]), {name: "InvalidStateError"})
    await assert.rejects(create(undefined), {name: "InvalidStateError"})
    assert.deepEqual(asked[0].excludeCredentials, [{type: "public-key", id}])
    assert.deepEqual(asked[1].excludeCredentials, [])
  })

  test("an answer to an append the page cannot read keeps the addition: the next press finds it landed, with no ceremony and no second POST", async () => {
    const net = world()
    const {browser, env, press, error, doc, identifier} = await opened(net)
    env.garble()
    await press("alice")
    assert.match(error(), /could not be reached/)
    assert.equal(doc.getElementById("add-note").textContent, KEPT)
    browser.calls.length = 0
    await press("alice")
    assert.equal(error(), "")
    assert.deepEqual(browser.calls, [])
    assert.equal(env.wire.posts.length, 1)
    assert.equal(net.logs.get(identifier).filter((entry) => entry.key?.kid === identity.keys.passkey_2.kid).length, 1)
    assert.equal(doc.getElementById("add-note").hidden, true)
  })

  test("a removal the person cancels leaves a kept addition and its note, and the addition is tried again with no ceremony", async () => {
    const net = world()
    const {browser, env, press, error, doc, removeRow} = await opened(net, {before: ({env}) => withDevice(env)})
    env.lose()
    await press("alice")
    assert.equal(doc.getElementById("add-note").textContent, KEPT)
    const sign = browser.assert
    browser.assert = async () => {
      throw Object.assign(new Error("not allowed"), {name: "NotAllowedError"})
    }
    await removeRow(identity.keys.device_1.kid)
    assert.equal(error(), "The passkey was not used. Try again when you are ready.")
    assert.equal(doc.getElementById("add-note").textContent, KEPT)
    assert.equal(doc.getElementById("add-note").hidden, false)
    browser.assert = sign
    browser.calls.length = 0
    await press("alice")
    assert.equal(error(), "")
    assert.deepEqual(browser.calls, [])
    assert.deepEqual(env.wire.posts, [env.wire.posts[0], env.wire.posts[0]])
  })

  test("a removal that lands overtakes a kept addition that had not: its next try is refused and dropped, never a second copy", async () => {
    const net = world()
    const {browser, env, press, error, doc, removeRow, identifier} = await opened(net, {before: ({env}) => withDevice(env)})
    env.lose()
    await press("alice")
    const addition = env.wire.posts[0]
    await removeRow(identity.keys.device_1.kid)
    assert.equal(error(), "")
    browser.calls.length = 0
    await press("alice")
    assert.equal(error(), "Your account changed while this page was open. Start again.")
    assert.deepEqual(browser.calls, [], "the kept addition was tried, with no ceremony")
    assert.equal(env.wire.posts.filter((body) => body === addition).length, 2)
    assert.equal(doc.getElementById("add-note").hidden, true, "and dropped")
    const copies = () => net.logs.get(identifier).filter((entry) => entry.key?.kid === identity.keys.passkey_2.kid).length
    assert.equal(copies(), 0)
    await press("alice")
    assert.equal(error(), "")
    assert.equal(copies(), 1)
  })

  test("a removal that lands after a kept addition that had landed: the next try finds it, never a second copy", async () => {
    const net = world()
    const {browser, env, press, error, removeRow, identifier} = await opened(net, {wrap: failingReadAfterWrite, before: ({env}) => withDevice(env)})
    await press("alice")
    assert.match(error(), /could not be reached/)
    const addition = env.wire.posts[0]
    await removeRow(identity.keys.device_1.kid)
    browser.calls.length = 0
    await press("alice")
    assert.equal(error(), "")
    assert.deepEqual(browser.calls, [])
    assert.equal(env.wire.posts.filter((body) => body === addition).length, 1)
    assert.equal(net.logs.get(identifier).filter((entry) => entry.key?.kid === identity.keys.passkey_2.kid).length, 1)
  })

  test("both pages that add a passkey name the field for the account's name", () => {
    for (const page of ["devices", "recover"]) {
      const html = readFileSync(new URL(`../../account/${page}.html`, import.meta.url), "utf8")
      assert.match(html, /<label for="passkey-name">Your account's name<\/label>/, page)
      assert.match(html, /The new passkey shows this name when you pick it\./, page)
    }
    assert.doesNotMatch(readFileSync(new URL("../../account/devices.html", import.meta.url), "utf8"), /on this device or another/)
  })
})

describe("/account/recover", () => {
  test("removes a key, adds a second code, then replaces everything with a new code, each signed by the code", async () => {
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const place = await here(env)
    const recovery = await Recovery.open(env, place, code)
    await recovery.removeKey(identity.keys.passkey_1.kid)
    assert.deepEqual(recovery.state.keys, [])

    const second = await recovery.drawCode()
    await recovery.addCode()
    assert.equal(recovery.state.recovery.length, 2)
    assert.ok(await Recovery.open(env, place, second), "the second code recovers too")

    const replacement = await recovery.drawCode()
    net.lose(`/directory/v1/${identifier}/append`)
    await assert.rejects(recovery.replace(), Unreachable)
    await recovery.submit()
    assert.equal(recovery.state.recovery.length, 1)
    await assert.rejects(Recovery.open(env, place, code), {reason: "code_replaced"})
    const fresh = await Recovery.open(env, place, replacement)
    assert.equal(fresh.identifier, identifier)
  })

  test("adds a passkey labelled with the account's own name, and refuses another account's name", async () => {
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const place = await here(env)
    const recovery = await Recovery.open(env, place, code)
    await recovery.removeKey(identity.keys.passkey_1.kid)
    net.handles.set("bob", "per_" + "1".repeat(64))
    await assert.rejects(recovery.addPasskey("bob"), {reason: "name_elsewhere"})
    await recovery.addPasskey("alice")
    const {state} = await walk(net.logs.get(identifier))
    assert.equal(state.keys[0].credential_id, identity.keys.passkey_1.credential_id)
  })

  test("an entry the account service refuses is dropped, and Try again is not offered for it", async () => {
    const net = world()
    const account = await accountWithPasskey(net)
    const env = recordingPosts({...account.env})
    const device = identity.keys.device_1
    env.wire.before = async () => {
      const flow = adding(account.env, await here(account.env), await readDevice(new URLSearchParams({key: device.public, alg: "ed25519", kind: "device", code: device.kid.slice(7, 23)})))
      await flow.sign()
      await flow.send()
    }
    const doc = documentFor("recover")
    await recoveryRun(doc, env)
    doc.getElementById("code-input").value = account.code
    await doc.getElementById("enter-code").click()
    doc.getElementById("keys").children[0].children[1].click()
    await doc.getElementById("keys").children[0].children[2].click()
    assert.equal(doc.getElementById("account-error").textContent, "Your account changed while this page was open. Start again.")
    assert.equal(doc.getElementById("retry").hidden, true)
    assert.equal(env.wire.posts.length, 1)
  })

  test("an answer the page cannot read keeps the entry, and Try again finds it landed", async () => {
    const net = world()
    const account = await accountWithPasskey(net)
    const env = recordingPosts({...account.env})
    const doc = documentFor("recover")
    await recoveryRun(doc, env)
    doc.getElementById("code-input").value = account.code
    await doc.getElementById("enter-code").click()
    env.garble()
    doc.getElementById("keys").children[0].children[1].click()
    await doc.getElementById("keys").children[0].children[2].click()
    assert.match(doc.getElementById("account-error").textContent, /could not be reached/)
    assert.equal(doc.getElementById("retry").hidden, false)
    await doc.getElementById("retry").click()
    assert.equal(doc.getElementById("account-error").textContent, "")
    assert.equal(doc.getElementById("keys").children.length, 0)
    assert.equal(env.wire.posts.length, 1)
  })

  test("names a passkey's maker on the add_key the code signs, when its creation reported one", async () => {
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const second = await authenticator(identity.keys.passkey_2, identifier, APPLE)
    const recovery = await Recovery.open({...env, passkeys: second}, await here(env), code)
    await recovery.addPasskey("alice")
    const added = net.logs.get(identifier).at(-1)
    assert.equal(added.key.kid, identity.keys.passkey_2.kid)
    assert.equal(added.aaguid, APPLE)
  })
})

// The pages' DOM as their HTML declares it: every element with an id,
// enough of each for `run` to wire it and a test to click it.
function documentFor(page) {
  class Element {
    constructor(id = "", tag = undefined) {
      Object.assign(this, {id, tag, children: [], handlers: {}, hidden: false, disabled: false, checked: false, textContent: "", value: ""})
    }
    setAttribute(name, value) {
      this[name] = value
    }
    removeAttribute(name) {
      delete this[name]
    }
    append(...children) {
      this.children.push(...children)
    }
    replaceChildren(...children) {
      this.children = children
    }
    addEventListener(event, handler) {
      this.handlers[event] = handler
    }
    click() {
      return this.handlers.click()
    }
  }
  const html = readFileSync(new URL(`../../account/${page}.html`, import.meta.url), "utf8")
  // An element starts hidden as its tag says, as a browser draws it, and
  // one holding text alone starts with that text.
  const elements = new Map(
    [...html.matchAll(/(<[^>]*\bid="([^"]+)"[^>]*>)(?:([^<]*)<\/)?/g)].map(([, tag, id, text = ""]) => [
      id,
      Object.assign(new Element(id), {hidden: /\shidden[\s>]/.test(tag), textContent: text})
    ])
  )
  const sections = [...html.matchAll(/<section id="([^"]+)"/g)].map(([, id]) => elements.get(id))
  return {
    getElementById: (id) => elements.get(id),
    querySelectorAll: () => sections,
    createElement: (tag) => new Element("", tag),
    createTextNode: (textContent) => ({textContent})
  }
}

// `env` whose next log read after a write fails, as a network that drops
// once the write was answered.
function failingReadAfterWrite(env) {
  const original = env.fetch
  let failNext = false
  env.fetch = async (url, init) => {
    if (init?.method === "POST") {
      const response = await original(url, init)
      failNext = true
      return response
    }
    if (failNext && url.includes("/directory/v1/per_")) {
      failNext = false
      throw new TypeError("network")
    }
    return original(url, init)
  }
  return env
}

describe("review regressions", () => {
  test("keeps the four signed objects before the first request is sent, and sends the kept bytes", async () => {
    const net = world()
    const storage = memoryStorage()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const creation = await Creation.open(environment(passkey, net, {storage}))
    await creation.begin("alice")
    await creation.savedCode()
    assert.equal(net.logs.size, 0, "nothing is sent at I saved it")
    const [kept] = creation.attempts.list()
    assert.equal(kept.genesis.kind, "genesis")
    assert.equal(kept.add_key.kind, "add_key")
    assert.equal(JSON.parse(kept.accept.bytes).body.policy_version, "v1")
    assert.equal(JSON.parse(kept.claim.bytes).body.handle, "alice")
    await creation.submit()
    assert.deepEqual(net.sent.map((request) => jcs(request)), [kept.accept.bytes, kept.claim.bytes])
  })

  test("a resume accepts only the version the person accepted, and a newer one only when asked again", async () => {
    const policy = {version: "v1", url: `${ORIGIN}/terms`}
    const net = world({policy})
    const storage = memoryStorage()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const first = await Creation.open(environment(passkey, net, {storage}))
    const code = await first.begin("alice")
    await first.savedCode()
    net.lose("/directory/v1/register")
    await assert.rejects(first.submit(), Unreachable)

    policy.version = "v2"
    net.required.version = "v2"
    const env = environment(passkey, net, {storage})
    env.clock.now += 10 * 60 * 1000
    const resumed = await Creation.open(env)
    await resumed.resume(resumed.attempts.list()[0], code)
    await assert.rejects(resumed.submit(), {reason: "policy_changed"})
    assert.deepEqual(
      net.sent.filter((request) => request.operation === "policy.accept").map((request) => request.body.policy_version),
      ["v1"],
      "the expired v1 acceptance is signed again as v1, never as v2"
    )
    resumed.acceptPolicy()
    await resumed.submit()
    assert.deepEqual(
      net.sent.filter((request) => request.operation === "policy.accept").map((request) => request.body.policy_version),
      ["v1", "v2"]
    )
    assert.equal(net.handles.get("alice"), resumed.attempt.identifier)
  })

  test("sends a kept registry request once: after a lost response it is signed again with a fresh nonce", async () => {
    const net = world()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const creation = await Creation.open(environment(passkey, net))
    await creation.begin("alice")
    await creation.savedCode()
    net.lose("/v1/legal/accept")
    await assert.rejects(creation.submit(), Unreachable)
    await creation.submit()
    const accepts = net.sent.filter((request) => request.operation === "policy.accept")
    assert.equal(accepts.length, 2)
    assert.notEqual(accepts[0].nonce, accepts[1].nonce)
  })

  test("words every field of every registry operation's signed body", () => {
    const bodies = {
      "handle.claim": {handle: "mira"},
      "policy.accept": {policy_version: "2026-11"},
      "tokens.mint": {label: "laptop token"},
      "appeal.file": {action_type: "takedown", action_ref: "case-123", argument: "This names another entry."},
      "publisher.claim": {slug: "example.com"},
      "publisher.verify": {slug: "example.com", label: "founder token"}
    }
    for (const [operation, body] of Object.entries(bodies)) {
      const request = structuredClone(signIn.requests.registry.request)
      Object.assign(request.registry_request, {operation, body})
      const words = describeRequest(request)
      for (const value of Object.values(body)) assert.ok(words.includes(value), `${operation}: ${words}`)
      assert.ok(words.includes("cyfr.run"), words)
    }
  })

  test("devices: a removal whose log read failed is sent again unchanged, without another passkey prompt", async () => {
    const net = world()
    const account = await accountWithPasskey(net)
    const device = identity.keys.device_1
    const flow = adding(account.env, await here(account.env), await readDevice(new URLSearchParams({key: device.public, alg: "ed25519", kind: "device", code: device.kid.slice(7, 23)})))
    await flow.sign()
    await flow.send()
    const doc = documentFor("devices")
    await devicesRun(doc, failingReadAfterWrite(account.env))
    await doc.getElementById("open").click()
    const row = doc.getElementById("keys").children[1]
    row.children[1].click()
    const remove = row.children[2]
    await remove.click()
    assert.match(doc.getElementById("list-error").textContent, /could not be reached/)
    const prompts = account.passkey.calls.length
    await remove.click()
    assert.equal(doc.getElementById("list-error").textContent, "")
    assert.equal(account.passkey.calls.length, prompts)
    assert.equal(doc.getElementById("keys").children.length, 1)
    assert.equal(net.logs.get(account.identifier).length, 4)
  })

  test("recover: an entry whose log read failed stays pending, and Retry sends it again", async () => {
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const doc = documentFor("recover")
    await recoveryRun(doc, failingReadAfterWrite(env))
    doc.getElementById("code-input").value = code
    await doc.getElementById("enter-code").click()
    doc.getElementById("keys").children[0].children[1].click()
    await doc.getElementById("keys").children[0].children[2].click()
    assert.equal(net.logs.get(identifier).length, 3)
    assert.match(doc.getElementById("account-error").textContent, /could not be reached/)
    assert.equal(doc.getElementById("retry").hidden, false)
    await doc.getElementById("retry").click()
    assert.equal(doc.getElementById("account-error").textContent, "")
    assert.equal(doc.getElementById("keys").children.length, 0)
    assert.equal(net.logs.get(identifier).length, 3)
  })
})

// `env` whose policy URL, `${ORIGIN}/terms`, answers `answer()`; every
// other request goes to the world.
function servingTerms(env, answer) {
  const world = env.fetch
  env.terms = 0
  env.fetch = async (url, init) => {
    if (new URL(url).pathname !== "/terms") return world(url, init)
    env.terms++
    return answer()
  }
  return env
}

const TERMS = {name: "terms", title: "Terms of Service", content_markdown: "# Terms\n\n<script>alert(1)</script> [x](javascript:alert)"}
const termsAnswer = () => ({status: 200, text: async () => JSON.stringify(TERMS)})
const settled = () => new Promise((resolve) => setImmediate(resolve))
const text = (node) => node.textContent || node.children.map(text).join("")
const tags = (node) => (node.tag ? [node.tag, ...node.children.flatMap(tags)] : [])

describe("/account/new terms", () => {
  test("draws the terms policy.url serves beside the version accepted, and drops the link to them", async () => {
    const doc = documentFor("new")
    await createdRun(doc, servingTerms({...environment(null, world()), location: {hash: ""}}, termsAnswer))
    await settled()
    const box = doc.getElementById("terms")
    assert.equal(box.hidden, false)
    assert.deepEqual(box.children.flatMap(tags), ["h2", "p"])
    assert.equal(text(box.children[1]), "<script>alert(1)</script> x")
    assert.equal(doc.getElementById("policy-link").textContent, "Terms of Service")
    assert.equal(doc.getElementById("policy-link").href, undefined)
    assert.equal(doc.getElementById("policy-version").textContent, ", version v1")
  })

  test("keeps the link to policy.url when the terms cannot be read", async () => {
    for (const answer of [() => ({status: 404, text: async () => "{}"}), () => ({status: 200, text: async () => "<html>"}), () => Promise.reject(new TypeError("network"))]) {
      const doc = documentFor("new")
      await createdRun(doc, servingTerms({...environment(null, world()), location: {hash: ""}}, answer))
      await settled()
      assert.equal(doc.getElementById("terms").hidden, true)
      assert.deepEqual(doc.getElementById("terms").children, [])
      assert.equal(doc.getElementById("policy-link").href, `${ORIGIN}/terms`)
      assert.equal(doc.getElementById("policy-version").textContent, ", version v1")
    }
  })

  test("asks for no terms when the registry names no policy", async () => {
    const doc = documentFor("new")
    const env = servingTerms({...environment(null, world({policy: null})), location: {hash: ""}}, termsAnswer)
    await createdRun(doc, env)
    await settled()
    assert.equal(env.terms, 0)
    assert.equal(doc.getElementById("acceptance").hidden, true)
    assert.deepEqual(doc.getElementById("terms").children, [])
  })

  test("draws the terms again when the registry asks for them after they changed", async () => {
    const doc = documentFor("new")
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const env = servingTerms({...environment(passkey, world({required: "v2"})), location: {hash: ""}}, termsAnswer)
    await createdRun(doc, env)
    await settled()
    doc.getElementById("name").value = "alice"
    doc.getElementById("accept").checked = true
    doc.getElementById("accept").handlers.change()
    await doc.getElementById("create").click()
    await doc.getElementById("saved").click()
    await settled()
    assert.equal(doc.getElementById("policy-again").hidden, false)
    assert.equal(env.terms, 2)
    const box = doc.getElementById("terms-again")
    assert.equal(box.hidden, false)
    assert.deepEqual(box.children.flatMap(tags), ["h2", "p"])
    assert.equal(doc.getElementById("policy-again-link").textContent, "Terms of Service")
    assert.equal(doc.getElementById("policy-again-version").textContent, ", version v1")
  })
})

describe("ways on", () => {
  const refused = () => Object.assign(new Error("The operation either timed out or was not allowed."), {name: "NotAllowedError"})

  test("a refused passkey on the sign page offers adding one with the recovery code, carrying the request", async () => {
    const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
    const text = signIn.fragments.requests.sign_in
    const doc = documentFor("sign")
    let refuse = true
    const passkey = {
      async assert() {
        if (refuse) throw refused()
        throw new Unreachable()
      }
    }
    run_sign(doc, {location: {hash: `#${text}`}, now: () => now, passkeys: passkey, navigate: () => assert.fail("navigated")})
    assert.equal(doc.getElementById("ways").hidden, true)
    assert.equal(doc.getElementById("recover-link").href, `recover#request=${text}`)
    assert.equal(doc.getElementById("offer-recover-link").href, `recover#request=${text}`)
    await doc.getElementById("use-passkey").click()
    assert.equal(doc.getElementById("ask-error").textContent, "The passkey was not used. Try again when you are ready.")
    assert.equal(doc.getElementById("ways").hidden, false)
    refuse = false
    await doc.getElementById("use-passkey").click()
    assert.match(doc.getElementById("ask-error").textContent, /could not be reached/)
    assert.equal(doc.getElementById("ways").hidden, true)
  })

  test("a refused passkey on a sign-in offers a passkey made here, which goes back to the CYFR for the account named", async () => {
    const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
    const net = world()
    const {identifier} = await accountWithPasskey(net)
    const here = await authenticator(identity.keys.passkey_2, null)
    const refusing = {...here, assert: async () => { throw refused() }}
    const text = signIn.fragments.requests.sign_in
    const request = signIn.requests.sign_in.request
    const doc = documentFor("sign")
    let went = null
    run_sign(doc, {...environment(refusing, net), now: () => now, location: {hash: `#${text}`}, navigate: (url) => (went = url)})
    assert.equal(doc.getElementById("offer-way").hidden, false)
    await doc.getElementById("use-passkey").click()
    assert.equal(doc.getElementById("ways").hidden, false)
    doc.getElementById("offer-start").click()
    assert.equal(doc.getElementById("offer").hidden, false)
    assert.equal(doc.getElementById("ask").hidden, true)

    for (const [typed, said] of [["Not A Name!", "A name is 1 to 39"], ["nobody", "No account has that name."]]) {
      doc.getElementById("offer-name").value = typed
      await doc.getElementById("offer-make").click()
      assert.match(doc.getElementById("offer-error").textContent, new RegExp(said))
      assert.equal(went, null)
    }

    doc.getElementById("offer-name").value = " Alice "
    await doc.getElementById("offer-make").click()
    const key = identity.keys.passkey_2
    const offered = {challenge: request.challenge, identifier, key: {kid: key.kid, alg: "es256", kind: "passkey", pub: key.public, credential_id: key.credential_id}}
    assert.equal(went, `${request.return}#${fragment(offered)}`)
    assert.equal(here.calls.length, 1)
    const {create} = here.calls[0]
    assert.deepEqual([create.userId, create.name, create.challenge.length], [userId(identifier), "@alice", 32])
  })

  test("offers no passkey made here for a confirmation or a registry signature", () => {
    const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
    for (const name of ["confirm", "registry"]) {
      const doc = documentFor("sign")
      run_sign(doc, {location: {hash: `#${signIn.fragments.requests[name]}`}, now: () => now, passkeys: {}, navigate: () => assert.fail("navigated")})
      assert.equal(doc.getElementById("offer-way").hidden, true, name)
    }
  })

  test("the recovery page sent a request offers to continue there once a passkey is added, and not before", async () => {
    const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
    const text = signIn.fragments.requests.sign_in
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const second = await authenticator(identity.keys.passkey_2, identifier)
    const doc = documentFor("recover")
    await recoveryRun(doc, {...env, passkeys: second, now: () => now, location: {hash: `#request=${text}`}})
    doc.getElementById("code-input").value = code
    await doc.getElementById("enter-code").click()
    assert.equal(doc.getElementById("return").hidden, true)
    doc.getElementById("passkey-name").value = "alice"
    await doc.getElementById("add-passkey").click()
    assert.equal(doc.getElementById("account-error").textContent, "")
    assert.equal(doc.getElementById("return").hidden, false)
    assert.equal(doc.getElementById("return-link").textContent, "Open your CYFR")
    assert.equal(doc.getElementById("return-link").href, `sign#${text}`)
  })

  test("the recovery page drops a request past its expiry and offers no way back", async () => {
    const expired = signIn.requests.sign_in.request.expires_at
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const second = await authenticator(identity.keys.passkey_2, identifier)
    const doc = documentFor("recover")
    await recoveryRun(doc, {...env, passkeys: second, now: () => expired, location: {hash: `#request=${signIn.fragments.requests.sign_in}`}})
    doc.getElementById("code-input").value = code
    await doc.getElementById("enter-code").click()
    doc.getElementById("passkey-name").value = "alice"
    await doc.getElementById("add-passkey").click()
    assert.equal(doc.getElementById("return").hidden, true)
  })

  test("the way back shows once the passkey lands, also when it landed through Retry after a lost read", async () => {
    const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
    const text = signIn.fragments.requests.sign_in
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const second = await authenticator(identity.keys.passkey_2, identifier)
    const doc = documentFor("recover")
    await recoveryRun(doc, failingReadAfterWrite({...env, passkeys: second, now: () => now, location: {hash: `#request=${text}`}}))
    doc.getElementById("code-input").value = code
    await doc.getElementById("enter-code").click()
    doc.getElementById("passkey-name").value = "alice"
    await doc.getElementById("add-passkey").click()
    assert.match(doc.getElementById("account-error").textContent, /could not be reached/)
    assert.equal(doc.getElementById("return").hidden, true)
    await doc.getElementById("retry").click()
    assert.equal(doc.getElementById("account-error").textContent, "")
    assert.equal(doc.getElementById("keys").children.length, 2)
    assert.equal(doc.getElementById("return").hidden, false)
    assert.equal(doc.getElementById("return-link").href, `sign#${text}`)
  })

  test("an answer the browser gives after the page gave up is ignored", async () => {
    let fire = null
    let answer = null
    const timers = {setTimeout: (f) => ((fire = f), 1), clearTimeout: () => {}}
    const late = {create: () => new Promise((resolve) => (answer = resolve))}
    const pending = passkeys(late, RP_ID, {limit: 5, timers}).create({userId: new Uint8Array(32), name: "@alice", challenge: new Uint8Array(32)})
    fire()
    answer({rawId: new Uint8Array(16), response: {getPublicKey: () => null, getPublicKeyAlgorithm: () => -7}})
    const error = await pending.then(() => assert.fail("used the late answer"), (e) => e)
    assert.equal(error.reason, "timed_out")
  })

  test("Remove asks first: Keep sends nothing, and the row's own Remove removes", async () => {
    const net = world()
    const account = await accountWithPasskey(net)
    const doc = documentFor("recover")
    await recoveryRun(doc, account.env)
    doc.getElementById("code-input").value = account.code
    await doc.getElementById("enter-code").click()
    const row = doc.getElementById("keys").children[0]
    const [label, ask] = row.children
    ask.click()
    assert.deepEqual(row.children.map((child) => child.textContent), [label.textContent, `Remove ${label.textContent}? It stops working at every CYFR.`, "Remove", "Keep"])
    row.children[3].click()
    assert.deepEqual(row.children, [label, ask])
    assert.equal(net.logs.get(account.identifier).length, 2)
    ask.click()
    await row.children[2].click()
    assert.equal(net.logs.get(account.identifier).length, 3)
    assert.equal(doc.getElementById("keys").children.length, 0)
  })

  test("a ceremony the browser leaves unanswered is given up after its limit, with a sentence", async () => {
    let fire = null
    const timers = {setTimeout: (f) => ((fire = f), 1), clearTimeout: () => {}}
    const hanging = {get: ({signal}) => new Promise((_, reject) => signal.addEventListener("abort", () => reject(Object.assign(new Error("aborted"), {name: "AbortError"}))))}
    const pending = passkeys(hanging, RP_ID, {limit: 5, timers}).assert({challenge: new Uint8Array(32)})
    fire()
    const error = await pending.then(() => assert.fail("answered"), (e) => e)
    assert.equal(error.reason, "timed_out")
    assert.equal(words(error), "Your browser did not answer within two minutes, so this page stopped waiting. Try again.")
    const refusing = {get: async () => { throw refused() }}
    const cancelled = await passkeys(refusing, RP_ID, {limit: 5, timers}).assert({challenge: new Uint8Array(32)}).catch((e) => e)
    assert.equal(cancelled.name, "NotAllowedError")
  })

  test("an account made for a CYFR's request goes on to it by Open your CYFR, naming no address", async () => {
    const doc = documentFor("new")
    const passkey = await authenticator(identity.keys.passkey_1, null)
    await createdRun(doc, {...environment(passkey, world({policy: null})), location: {hash: `#request=${signIn.fragments.requests.sign_in}`}})
    doc.getElementById("name").value = "alice"
    doc.getElementById("name").handlers.input()
    await doc.getElementById("create").click()
    await doc.getElementById("saved").click()
    await settled()
    assert.equal(doc.getElementById("done-return").hidden, false)
    assert.equal(doc.getElementById("continue").textContent, "Open your CYFR")
  })

  test("the finished and recovery-code pages link on, and promise no code that cannot be had", () => {
    const html = (page) => readFileSync(new URL(`../../account/${page}.html`, import.meta.url), "utf8")
    assert.match(html("new").match(/<section id="done"[\s\S]*?<\/section>/)[0], /<a href="devices">/)
    for (const page of ["new", "recover"]) assert.doesNotMatch(html(page), /nobody can make you another/i)
    for (const page of ["devices", "add"]) assert.match(html(page), /<div id="ways" hidden>[\s\S]*?href="recover"[\s\S]*?Add a passkey with your recovery code/)
  })

  test("the sign page shows the way in by recovery code before any refusal, and says where a passkey made here is approved", () => {
    const sign = readFileSync(new URL("../../account/sign.html", import.meta.url), "utf8")
    const ask = sign.match(/<section id="ask" hidden>[\s\S]*?<\/section>/)[0]
    const shown = ask.slice(0, ask.indexOf('<div id="ways" hidden>'))
    assert.match(shown, /<a href="recover" id="recover-link">Add a passkey with your recovery code<\/a>/)
    assert.match(ask.slice(ask.indexOf('<div id="ways" hidden>')), /approve it in the CYFR app or on your CYFR box's screen/)
    const offer = sign.match(/<section id="offer" hidden>[\s\S]*?<\/section>/)[0]
    assert.match(offer, /approve that code in Your devices, in the CYFR app or on your CYFR box's screen/)
    assert.match(offer, /Neither the CYFR app nor a CYFR box signed in to your account\? <a href="recover" id="offer-recover-link">Add a passkey with your recovery code<\/a>/)
  })
})
