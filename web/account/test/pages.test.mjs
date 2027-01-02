// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {describe, test} from "node:test"

import {passkeys} from "../src/ceremony.js"
import {Refusal, b64, concat, digestOf, jcs, sha256, unb64, utf8} from "../src/encoding.js"
import {ed25519Key, follow, hash, next, passkeyAdded, signWith, userId, walk} from "../src/identity.js"
import {ANSWER_MS, Unreachable} from "../src/network.js"
import {attempts} from "../src/attempts.js"
import {BUILD} from "../src/build_mark.js"
import {asked} from "../src/native_sign_in.js"
import {deviceAdded, here, listing, namedByPasskey, removing, signedByPasskey} from "../src/pages/common.js"
import {readDevice, run as deviceRun} from "../src/pages/device.js"
import {run as devicesRun} from "../src/pages/devices.js"
import {calledHome} from "../src/pages/let_in.js"
import {remembered} from "../src/remembered.js"
import {Creation, run as createdRun} from "../src/pages/new.js"
import {run as publishingRun} from "../src/pages/publishing.js"
import {Recovery, run as recoveryRun} from "../src/pages/recover.js"
import {readSigned, run as run_sign, sign} from "../src/pages/sign.js"
import {digest, fragment, named, parseFragment} from "../src/sign_in.js"
import {ROUTES} from "../src/registry.js"
import {attempt, words} from "../src/view.js"
import {verifyAssertion} from "../src/webauthn.js"
import {placeOf} from "../../prism/shared/src/address.ts"
import {account as called} from "../../prism/shared/src/names.ts"

const read = (name) => JSON.parse(readFileSync(new URL(`../../../contracts/vectors/${name}`, import.meta.url), "utf8"))
const signIn = read("sign_in.json")
const nativeSignIn = read("native_sign_in.json")
const identity = read("identity.json")

// The fragment the CYFR app opens /account/device with for the vectors' key `device`.
const ATTEMPT = b64(new Uint8Array(32).fill(7))
const asks = ({public: key}, more = {}) => fragment({v: 2, attempt: ATTEMPT, key, expires_at: 1790000600000, ...more})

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
// as cyfr.run checks it (a genesis walked, and an entry with the log it is
// appended to), and `lose(path)` drops the answer to the next write on a path
// after applying it, as a network that fails on the way back does. The
// `refuseOnce(path, wait)` refuses the next request whose path begins so, as asked too often, and
// `answerOnce(path, status, body, headers)` answers the next write on a path so, doing nothing. The
// current terms are `policy`'s, which a test changes as an operator does: an
// acceptance of another version is refused, and one that was taken stands.
function world({policy = {version: "v1", url: `${ORIGIN}/terms`}} = {}) {
  const logs = new Map()
  const accepted = new Map()
  const handles = new Map()
  const sent = []
  const losing = new Set()
  const busy = new Map()
  const instead = new Map()
  const json = (status, body, headers = {}) => ({status, headers: new Headers(headers), text: async () => (typeof body === "string" ? body : JSON.stringify(body))})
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
    const {state} = await follow(entries)
    if (entry.seq <= state.seq && jcs(entries[entry.seq]) === jcs(entry)) return json(200, {identifier, seq: entry.seq, result: "exists", head: state.head})
    if (entry.prev !== state.head) return json(409, {error: "stale_head", head: state.head})
    const {error} = await walk([...entries, entry])
    if (error) return json(422, {error: "unverified", reason: error.reason})
    entries.push(entry)
    return json(200, {identifier, seq: entry.seq, result: "accepted"})
  }

  async function registryWrite(path, body) {
    const request = JSON.parse(body)
    const {state} = await walk(logs.get(request.identifier))
    const {sig, ...unsigned} = request
    if (typeof sig === "string") {
      const pub = state.recovery[0]
      const key = await crypto.subtle.importKey("raw", unb64(pub, 32), {name: "Ed25519"}, false, ["verify"])
      if (!(await crypto.subtle.verify("Ed25519", key, unb64(sig, 64), utf8(jcs(unsigned))))) return envelope(401, "BAD_SIGNATURE")
    } else {
      const passkey = state.keys.find((key) => key.kind === "passkey" && key.kid === request.signer)
      const proof = Object.fromEntries(Object.entries(sig).map(([part, text]) => [part, unb64(text, 1, 16384)]))
      if (!passkey || (await verifyAssertion(proof, unb64(passkey.pub, 65), await sha256(utf8(jcs(unsigned))), ORIGIN, RP_ID)) !== "ok") return envelope(401, "BAD_SIGNATURE")
    }
    sent.push(request)
    if (path.startsWith("/v1/tokens/")) return typeof sig === "string" ? envelope(401, "BAD_SIGNATURE") : tokenWrite(request)
    if (path === "/v1/legal/accept") {
      if (request.body.policy_version !== policy.version) return envelope(412, "POLICY_ACCEPTANCE_REQUIRED")
      accepted.set(request.identifier, request.body.policy_version)
      return json(200, {accepted: request.body.policy_version})
    }
    if (policy && !accepted.has(request.identifier)) return envelope(412, "POLICY_ACCEPTANCE_REQUIRED")
    const holder = handles.get(request.body.handle)
    if (holder && holder !== request.identifier) return envelope(409, "SLUG_TAKEN")
    if (net.refused.has(request.body.handle)) return envelope(400, net.refused.get(request.body.handle))
    if (!holder && [...handles.values()].includes(request.identifier)) return envelope(409, "ALREADY_CLAIMED")
    handles.set(request.body.handle, request.identifier)
    return json(200, {handle: request.body.handle})
  }

  // The refusal of a server asked too often, as the directory words it and as
  // the registry does, each naming the wait in `Retry-After`.
  const tooOften = (pathname, wait) => {
    const headers = wait === null ? {} : {"Retry-After": String(wait)}
    if (pathname.startsWith("/directory/")) return json(429, {error: "rate_limited", retry_after: wait}, headers)
    return json(429, {errors: [{code: "RATE_LIMITED", message: "rate limit exceeded"}]}, headers)
  }

  // The keys the registry holds, each with whose it is and its text's stand-in,
  // of the namespaces an account may publish under: its name, and publishers it
  // is a member of.
  const tokens = []
  const publishers = new Map()
  function tokenWrite({operation, identifier, body}) {
    const own = [
      ...[...handles].filter(([, holder]) => holder === identifier).map(([namespace]) => ({namespace, kind: "personal"})),
      ...(publishers.get(identifier) ?? []).map((namespace) => ({namespace, kind: "publisher", role: "member"}))
    ]
    const listed = ({by: _by, token: _token, ...token}) => token
    if (operation === "tokens.list") return json(200, {namespaces: own, tokens: tokens.filter(({by}) => by === identifier).map(listed)})
    if (operation === "tokens.revoke") {
      const at = tokens.findIndex(({id, by}) => id === body.id && by === identifier)
      if (at < 0) return envelope(404, "TOKEN_NOT_FOUND")
      tokens.splice(at, 1)
      return json(200, {id: body.id})
    }
    if (!own.some(({namespace}) => namespace === body.namespace)) return envelope(403, "NOT_YOUR_NAMESPACE")
    const n = String(tokens.length + 1)
    const made = {id: `0f8fad5b-d9cb-469f-a165-${n.padStart(12, "0")}`, ...body, created_at: "2026-09-21T14:13:20Z", token: `cyfr_pt_${n.padStart(52, "a").replace(/\d/g, (d) => "bcdefghijk"[d])}`}
    tokens.unshift({...made, by: identifier})
    return json(200, made)
  }

  async function fetch(url, init = {}) {
    const {pathname, search} = new URL(url)
    for (const [path, wait] of busy) {
      if (!pathname.startsWith(path)) continue
      busy.delete(path)
      return tooOften(pathname, wait)
    }
    if (pathname === "/account/config.json") return json(200, {directory: ORIGIN, registry: ORIGIN, policy})
    if (pathname === "/.well-known/cyfr-registry.json") return net.discovery ? json(200, net.discovery) : json(404, {error: "not_found"})
    if (pathname.startsWith("/v1/handles/")) {
      const name = decodeURIComponent(pathname.slice("/v1/handles/".length))
      const holder = handles.get(name)
      if (!holder) return envelope(404, "HANDLE_NOT_FOUND")
      return json(200, {protocol: "cyfr-handle/v1", registry: RP_ID, handle: name, identifier: holder, directory: ORIGIN})
    }
    if (pathname.startsWith("/v1/identities/")) {
      const identifier = pathname.split("/")[3]
      const held = [...handles].find(([, holder]) => holder === identifier)
      if (!held) return envelope(404, "HANDLE_NOT_FOUND")
      return json(200, {protocol: "cyfr-handle/v1", registry: RP_ID, handle: held[0], identifier, directory: ORIGIN})
    }
    if (init.method === "POST") {
      const other = instead.get(pathname)
      if (instead.delete(pathname)) return json(...other)
      const answer = pathname.startsWith("/directory/") ? await directoryWrite(pathname, init.body) : await registryWrite(pathname, init.body)
      if (losing.delete(pathname)) throw new TypeError("network")
      return net.answers ? json(200, net.answers) : answer
    }
    const identifier = pathname.split("/")[3]
    const entries = logs.get(identifier)
    if (!entries) return json(404, {error: "not_found"})
    const after = Number(new URLSearchParams(search).get("after"))
    return json(200, {identifier, from: after + 1, next: null, head: await hash(entries.at(-1)), length: entries.length, entries: entries.slice(after + 1)})
  }

  // `refused` holds the names that the registry gives to nobody, each with its
  // code: it says so at the claim alone, and to a read that the name is free.
  // `answers`, while it is set, is what every write is answered with once it is done.
  const net = {fetch, logs, handles, sent, tokens, publishers, refused: new Map(), answers: null, lose: (path) => losing.add(path), refuseOnce: (path, wait) => busy.set(path, wait), answerOnce: (path, ...answer) => instead.set(path, answer)}
  return net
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
    location: {hash: ""},
    passkeys,
    fetch: net.fetch,
    storage,
    readdress: () => {},
    navigate: () => {},
    leaving: () => {},
    asksToLeave: () => {},
    anewAfter: () => {},
    after: (ms, does) => void setTimeout(does, ms).unref?.(),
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

/** What is said where the browser gives no passkey to pick, or its person picks none. */
const NONE_YET = "No passkey was used. If you are new to CYFR, get your @name first. If you already have an @name, try again, or use your recovery code."
const NONE_PICKED = "No passkey was used. Try again. If yours was removed, use another one, or your recovery code."

describe("/account/sign", () => {
  const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms

  test("answers a sign-in and a confirmation at their return, the passkey asked over the digest at this host", async () => {
    const signs = async (name, request, canned, signed) => {
      const passkey = cannedPasskey(signIn.answers[canned], (options) => {
        assert.equal(b64(options.challenge), signed, name)
        assert.equal(options.allow, undefined, name)
      })
      return sign(request, {passkeys: passkey})
    }
    const {request, digest: signed} = signIn.requests.sign_in
    const read = readSigned(signIn.fragments.requests.sign_in, now)
    assert.deepEqual(read, request)
    assert.equal(await signs("sign_in", read, "passkey_sign_in", signed), `${request.return}#${signIn.fragments.answers.passkey_sign_in}`)

    // A confirmation says what it changes.
    const change = words.cases.find((c) => !c.refused).request
    const url = await signs("confirm", readSigned(fragment(change), change.expires_at - 1), "passkey_confirm", b64(await digest(change)))
    const [at, answered] = url.split("#")
    assert.deepEqual([at, parseFragment(answered)], [change.return, {...signIn.answers.passkey_confirm.answer, challenge: change.challenge}])
  })

  test("signs no change that its request does not say, and asks for no passkey", async () => {
    const {request} = signIn.requests.confirm
    const passkeys = {assert: async () => assert.fail("a passkey was asked for")}
    await assert.rejects(sign(readSigned(signIn.fragments.requests.confirm, now), {passkeys}), {reason: "missing_field", detail: {field: "record"}})
    const doc = documentFor("sign")
    await run_sign(doc, {...environment(passkeys, world()), now: () => now, location: {hash: `#${fragment(request)}`}})
    assert.deepEqual([doc.getElementById("ask").hidden, doc.getElementById("refused-text").textContent], [true, `This page cannot show the whole change it is asked to sign, so nothing can be signed here. Ask for the change again at ${request.audience}.`])
  })

  // A signature that a registry takes is good for whoever gets it: a stranger's
  // page would have a key to publish with after one press.
  test("signs nothing for a registry, whoever asks: a stranger's request is refused before any prompt, on each page that signs one", async () => {
    const wire = read("registry_wire.json")
    const {identifier} = signIn.answers.passkey_sign_in.answer
    const audience = "https://evil.example"
    const operations = Object.values(wire.requests).map(({request}) => request)
    assert.ok(operations.some(({operation}) => operation === "tokens.mint"))
    for (const {signer: _signer, sig: _sig, ...asked} of operations) {
      const {request: like} = signIn.requests.sign_in
      const request = {...like, purpose: "registry", audience, return: `${audience}/keys`, registry_request: {...asked, identifier}}
      const text = fragment(request)
      assert.throws(() => readSigned(text, now), {reason: "invalid_field", detail: {field: "purpose"}}, asked.operation)
      for (const [page, run, hash] of [["sign", run_sign, `#${text}`], ["recover", recoveryRun, `#request=${text}`]]) {
        const net = world()
        net.logs.set(identifier, signIn.identity.entries)
        const doc = documentFor(page)
        const prompt = async () => assert.fail("a passkey was asked for")
        await run(doc, {...environment({assert: prompt, create: prompt}, net), now: () => now, location: {hash}, navigate: () => assert.fail("navigated")})
        const shown = doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
        assert.deepEqual([shown, doc.getElementById("refused-text").textContent], [["refused"], "This link does not work here."], `${page}, ${asked.operation}`)
      }
    }
  })

  /** The page asked `text` with these passkeys: what it shows, where it went, and a press of the key with that `id`. */
  const lettingIn = async (text, passkeys = {assert: async () => assert.fail("a passkey was asked for")}, at = now) => {
    const doc = documentFor("sign")
    const [went, addresses] = [[], []]
    const env = {...environment(passkeys, world(), {now: at}), location: {hash: `#${text}`}, navigate: (url) => void went.push(url), readdress: (address) => void addresses.push(address)}
    await run_sign(doc, env)
    const facts = () => doc.getElementById("what-facts").children.map((row) => (row.tag === "dd" ? row.children.map((line) => line.textContent).join() : row.textContent))
    const shown = () => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
    return {doc, env, went, addresses, facts, shown, press: async (id) => doc.getElementById(id).handlers.click()}
  }

  test("a CYFR is called on the page as the app calls it where it waits", () => {
    const audiences = Object.values(signIn.requests).map(({request}) => request.audience)
    for (const audience of [...audiences, "http://h-hm66mhqsq43xng7g77b4uinxcp.localhost", "http://localhost:4000"]) {
      assert.equal(calledHome(audience).replace(/^https?:\/\//, ""), placeOf(audience), audience)
    }
  })

  test("lets a computer in by words of its own, and hands the answer to the app alone", async () => {
    for (const [name, title, home] of [
      ["let_in", "Let this computer in?", "https://alice.example"],
      ["let_in_back", "Let this removed computer back in?", "https://alice.example"],
      ["let_in_by_link", "Let this computer in?", "nxcp, by private link"]
    ]) {
      const {request, digest: signed} = signIn.requests[name]
      const canned = {answer: {...signIn.answers.passkey_let_in.answer, challenge: request.challenge}}
      const passkey = cannedPasskey(canned, ({challenge, allow}) => assert.deepEqual([b64(challenge), allow], [signed, undefined], name))
      const {doc, went, addresses, facts, shown, press} = await lettingIn(signIn.fragments.requests[name], passkey)
      const text = (id) => doc.getElementById(id).textContent
      assert.deepEqual([shown(), text("what"), facts()], [["ask"], title, ["CYFR", home, "Code", "96aa d24e a69f 89ca"]], name)
      assert.equal(text("what-by"), "It can then read and do everything as you there, until you remove it.")
      // Who alone is to go on is said, and nothing is offered that leads elsewhere.
      assert.deepEqual(["care", "new-way", "recover-way", "start-again", "return"].map((id) => doc.getElementById(id).hidden), [false, true, true, true, true])
      assert.deepEqual([went, passkey.asked.length], [[], 0])
      await press("use-passkey")
      const link = `${nativeSignIn.scheme}:/account/let-in?answer=${fragment(canned.answer)}`
      assert.deepEqual([shown(), went, addresses], [["signed"], [link], ["sign"]], name)
      // Where the browser did nothing with it, a button does it again.
      await press("return")
      assert.deepEqual(went, [link, link])
      assert.ok(!doc.getElementById("opens").hidden)
    }
  })

  test("says nothing of the app to whoever signs in to a CYFR, or signs for a change there", async () => {
    const change = words.cases.find((c) => !c.refused).request
    for (const request of [signIn.requests.sign_in.request, change]) {
      const {doc, shown} = await lettingIn(fragment(request), undefined, request.expires_at - 1)
      assert.deepEqual(shown(), ["ask"])
      assert.ok(["care", "return", "opens"].every((id) => doc.getElementById(id).hidden))
    }
  })

  test("asks for no passkey to let a computer in once its time is over, and hands over nothing signed after it", async () => {
    const {request} = signIn.requests.let_in
    const text = signIn.fragments.requests.let_in
    const none = `${nativeSignIn.scheme}:/account/none?attempt=${request.challenge}`
    const late = await lettingIn(text, undefined, request.expires_at)
    assert.deepEqual(late.shown(), ["over"])
    await late.press("return")
    assert.deepEqual(late.went, [none])
    // It ends before the press, and while the passkey is asked for.
    for (const during of [false, true]) {
      const passkey = cannedPasskey(signIn.answers.passkey_let_in, () => (page.env.clock.now = request.expires_at))
      const page = await lettingIn(text, passkey, request.expires_at - 1)
      assert.deepEqual(page.shown(), ["ask"])
      if (!during) page.env.clock.now = request.expires_at
      await page.press("use-passkey")
      assert.deepEqual([page.shown(), page.went, passkey.asked.length], [["over"], [], during ? 1 : 0])
      assert.ok(page.doc.getElementById("opens").hidden)
    }
  })

  test("asks for no passkey for a request to let a computer in that ends later than any the app opens it with", async () => {
    const {request} = signIn.requests.let_in
    const {attempt_ms, clock_ms} = nativeSignIn.limits
    const text = signIn.fragments.requests.let_in
    const last = request.expires_at - attempt_ms - clock_ms
    assert.deepEqual((await lettingIn(text, undefined, last)).shown(), ["ask"])
    const late = await lettingIn(text, undefined, last - 1)
    assert.deepEqual([late.shown(), late.went], [["refused"], []])
    assert.match(late.doc.getElementById("refused-text").textContent, /^The CYFR app did not just make this link\./)
  })

  test("lets a computer in on no other page, and says what went wrong with a passkey", async () => {
    const text = signIn.fragments.requests.let_in
    assert.throws(() => readSigned(text, now), {reason: "bad_link"})
    for (const [page, run] of [["recover", recoveryRun], ["new", createdRun]]) {
      const doc = documentFor(page)
      await run(doc, {...environment({}, world()), now: () => now, location: {hash: `#request=${text}`}, navigate: () => assert.fail("navigated")})
      assert.equal(doc.getElementById("refused-text").textContent, "This link does not work here.", page)
    }
    const none = await lettingIn(text, {assert: async () => { throw Object.assign(new Error("none"), {name: "NotAllowedError"}) }})
    await none.press("use-passkey")
    assert.deepEqual([none.shown(), none.went, none.doc.getElementById("ask-error").textContent], [["ask"], [], NONE_PICKED])
  })

  test("refuses a request at its expiry, and takes one the millisecond before", () => {
    const {request} = signIn.requests.sign_in
    assert.throws(() => readSigned(fragment(request), request.expires_at), {reason: "expired"})
    assert.deepEqual(readSigned(fragment(request), request.expires_at - 1), request)
  })

  test("refuses a fragment past the bound before reading it", () => {
    assert.throws(() => readSigned("A".repeat(signIn.max_fragment_bytes + 1), now), {reason: "too_large"})
  })

  const words = JSON.parse(readFileSync(new URL("../../../contracts/vectors/confirm_words.json", import.meta.url), "utf8"))

  // contracts/vectors/confirm_words.json: the change a confirm request names,
  // once its record is found to be the one it signs; a request that carries
  // none, or one that is not, is refused, and nothing is signed.
  test("names the change a confirmation signs, only once its record is the one it signs", async () => {
    for (const c of words.cases) {
      const reading = async () => readSigned(fragment(c.request), c.request.expires_at - 1)
      if (c.refused) {
        await assert.rejects(reading().then(named), (error) => assert.deepEqual(error.toJSON(), {reason: c.refused, field: c.field}) ?? true, c.name)
        const passkey = cannedPasskey(signIn.answers.passkey_confirm, () => assert.fail(`${c.name}: a passkey was asked`))
        await assert.rejects(reading().then((read) => sign(read, {passkeys: passkey})), {reason: c.refused}, c.name)
        continue
      }
      const read = await reading()
      const change = await named(read)
      assert.deepEqual([change.what, change.facts], [c.says, c.facts], c.name)
    }
  })

  // What the page draws, from each vector: nothing to press before its
  // record is found to be the one it signs, then the change and its facts,
  // each value as text in an element of its own; a refused one shows no
  // part of the change.
  test("draws a change's facts as text, and nothing to press before its record is checked", async () => {
    for (const c of words.cases) {
      const doc = documentFor("sign")
      const env = {...environment(null, world()), location: {hash: `#${fragment(c.request)}`}, now: () => c.request.expires_at - 1}
      const running = run_sign(doc, env)
      assert.equal(doc.getElementById("ask").hidden, true, `${c.name}: asked before the check`)
      await running
      assert.deepEqual(drawn(doc, "what"), c.refused ? {what: "", facts: []} : {what: c.says, facts: c.facts}, c.name)
      assert.deepEqual([doc.getElementById("ask").hidden, doc.getElementById("refused").hidden], [Boolean(c.refused), !c.refused], c.name)
      if (c.refused) assert.match(doc.getElementById("refused-text").textContent, /^This page cannot show the whole change .* so nothing can be signed here\.( Ask for the change again at https:\/\/alice\.example\.)?$/, c.name)
    }
  })

  // A sign-in has no facts, so the empty list is left empty and takes no room.
  test("a request with no facts leaves their list empty, which takes no room", async () => {
    const {request} = signIn.requests.sign_in
    const doc = documentFor("sign")
    await run_sign(doc, {...environment(null, world()), location: {hash: `#${fragment(request)}`}, now: () => request.expires_at - 1})
    assert.equal(doc.getElementById("what-facts").children.length, 0)
    const read = (name) => readFileSync(new URL(`../src/${name}`, import.meta.url), "utf8")
    for (const page of ["sign", "recover"]) assert.doesNotMatch(read(`${page}.html`), /<dl class="facts"[^>]*>[^<]/, `${page}: white space is content`)
    assert.match(read("account.css"), /\.facts:empty \{\s*display: none;/)
    // However long a label is, its values have three fifths of a line beside it, and all of one on a narrow page.
    assert.match(read("account.css"), /\.facts \{[^}]*grid-template-columns: fit-content\(40%\) minmax\(0, 1fr\);/)
    assert.match(read("account.css"), /@media \(max-width: 34rem\) \{\s*\.facts \{\s*grid-template-columns: minmax\(0, 1fr\);/)
  })

  // A change of any size a CYFR asks (its bound, the vector's
  // max_preview_bytes) is read and drawn whole, beside the longest address
  // and title a request carries.
  test("draws the longest change a request carries whole", async () => {
    const {request} = words.cases.find((c) => !c.refused && c.request.record && !c.request.record.preview.details)
    const audience = `https://${[..."hhhh"].map((h) => h.repeat(61)).join(".")}.hhhhh:65535`
    const size = (value) => Buffer.byteLength(jcs(value))
    const preview = {...request.record.preview, home: audience, details: {long: Array.from({length: 22}, () => "x".repeat(920))}, labels: [["long", "Long"]]}
    preview.details.long.push("x".repeat(words.max_preview_bytes - size(preview) - 3))
    assert.equal(size(preview), words.max_preview_bytes)
    const record = {...request.record, home: audience, rp_id: new URL(audience).hostname, preview}
    const longest = {...request, audience, return: `${audience}/login`, record, title: "T".repeat(255), subject: await digestOf(utf8(jcs(record)))}
    const doc = documentFor("sign")
    await run_sign(doc, {...environment(null, world()), location: {hash: `#${fragment(longest)}`}, now: () => longest.expires_at - 1})
    assert.equal(doc.getElementById("ask").hidden, false, doc.getElementById("refused-text").textContent)
    assert.deepEqual(drawn(doc, "what").facts.slice(0, 2), [["CYFR", [audience]], ["Long", preview.details.long]])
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

  test("a name that the registry gives to nobody asks for another, and says why, for the account that is made", async () => {
    for (const [code, why] of [["RESERVED", "That name is reserved. Choose another."], ["INVALID_USERNAME", "Use lowercase letters, digits and single hyphens, 39 at most."]]) {
      const net = world({policy: null})
      net.refused.set("official", code)
      const doc = documentFor("new")
      const at = (id) => doc.getElementById(id)
      const env = environment(await authenticator(identity.keys.passkey_1, null), net)
      await createdRun(doc, env)
      at("name").value = "official"
      at("name").handlers.input()
      await at("create").click()
      await at("saved").click()
      const shown = () => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
      assert.deepEqual([shown(), at("rename-why").textContent, net.logs.size], [["rename"], why, 1])
      const reloaded = documentFor("new")
      await createdRun(reloaded, env)
      assert.equal(reloaded.getElementById("resume-name").textContent, "@official")
      at("rename-name").value = "alice"
      await at("rename-submit").click()
      assert.deepEqual([shown(), net.logs.size, net.handles.get("alice")], [["done"], 1, [...net.logs.keys()][0]])
    }
  })

  test("a tab whose attempt another tab finished with another name is done with that name", async () => {
    // The first name is free still, or somebody else's by now, or refused.
    for (const prepare of [() => {}, (net) => net.handles.set("alice", `per_${"0".repeat(64)}`), (net) => net.refused.set("alice", "RESERVED")]) {
      const net = world({policy: null})
      const env = environment(await authenticator(identity.keys.passkey_1, null), net)
      const other = await Creation.open(env)
      const code = await other.begin("alice")
      other.savedCode()
      const doc = documentFor("new")
      const at = (id) => doc.getElementById(id)
      let cut = false
      await createdRun(doc, {...env, fetch: (url, init) => (cut && url.includes("/v1/identities/") ? Promise.reject(new TypeError("network")) : env.fetch(url, init))})
      assert.equal(at("resume").hidden, false)
      other.rename("alice2")
      await other.submit()
      prepare(net)
      at("resume-code").value = code
      cut = true
      await at("resume-continue").click()
      assert.match(at("working-error").textContent, /could not be reached/, "nothing is said of the name until it is known")
      cut = false
      await at("retry").click()
      assert.deepEqual([at("done").hidden, at("done-name").textContent.split(" ")[0], other.attempts.list()], [false, "@alice2", []])
    }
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
    await assert.rejects(second.resume([kept], other.code), {reason: "other_code"})
    await assert.rejects(second.resume([kept], code.slice(0, -1) + (code.endsWith("0") ? "1" : "0")), {reason: "typo"})
    await second.resume([kept], code.toLowerCase().replaceAll("-", " "))
    await second.submit()
    assert.equal(net.handles.get("alice"), kept.identifier)
    assert.deepEqual(second.attempts.list(), [], "the attempt is removed once done")
  })

  test("each attempt this browser kept is named, and goes on by its own code", async () => {
    const net = world({policy: null})
    const env = environment(await authenticator(identity.keys.passkey_1, null), net)
    const codes = []
    for (const name of ["first", "second", "third"]) {
      const creation = await Creation.open(env)
      codes.push(await creation.begin(name))
      creation.savedCode()
      env.clock.now++
    }
    for (const [code, named, name] of [[codes[0], "@first or @second or @third", "first"], [codes[2], "@second or @third", "third"], [codes[1], "@second", "second"]]) {
      const doc = documentFor("new")
      const at = (id) => doc.getElementById(id)
      await createdRun(doc, env)
      assert.equal(at("resume-name").textContent, named)
      at("resume-code").value = code
      await at("resume-continue").click()
      assert.deepEqual([at("done").hidden, at("done-name").textContent.split(" ")[0], net.handles.has(name)], [false, `@${name}`, true])
    }
  })

  test("a page that waits for a code takes that of an attempt which another tab made since, and goes on from where that tab left one", async () => {
    const net = world({policy: null})
    const env = environment(await authenticator(identity.keys.passkey_1, null), net)
    const begun = async (name) => {
      const creation = await Creation.open(env)
      const code = await creation.begin(name)
      creation.savedCode()
      env.clock.now++
      return {creation, code}
    }
    const first = await begun("first")
    const docs = []
    for (const _each of ["first", "second"]) {
      docs.push(documentFor("new"))
      await createdRun(docs.at(-1), env)
      assert.equal(docs.at(-1).getElementById("resume").hidden, false)
    }
    const second = await begun("second")
    first.creation.rename("renamed")
    for (const [doc, {code}, name] of [[docs[0], second, "second"], [docs[1], first, "renamed"]]) {
      doc.getElementById("resume-code").value = code
      await doc.getElementById("resume-continue").click()
      assert.equal(doc.getElementById("done-name").textContent.split(" ")[0], `@${name}`)
    }
    assert.deepEqual([...net.handles.keys()], ["second", "renamed"])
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

describe("/account/device and /account/devices", () => {
  // The page opened by the app with `text`, or what that is for the account, on an account with a passkey.
  // `press` says what is shown after it: the section, what went wrong, and
  // where the browser was led.
  const openedByApp = async (text, {prepare = () => {}, storage = memoryStorage()} = {}) => {
    const net = world()
    const account = await accountWithPasskey(net)
    const env = recordingPosts({...account.env, storage})
    await prepare({...account, env})
    env.wire.posts.length = 0
    account.passkey.calls.length = 0
    const went = []
    const addresses = []
    if (typeof text === "function") text = text(account.identifier)
    const doc = documentFor("device")
    await deviceRun(doc, {...env, location: {hash: text && `#${text}`}, navigate: (url) => went.push(url), readdress: (address) => addresses.push(address)})
    const at = (id) => doc.getElementById(id)
    const shown = () => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
    const press = async (id = "use-passkey") => (await at(id).click(), [shown(), at("ask-error").textContent, went.length])
    return {...account, net, env, at, shown, press, went, addresses, doc, prompts: account.passkey.calls, keys: async () => (await walk(net.logs.get(account.identifier))).state.keys}
  }
  const {device_1: offered, device_2: held, passkey_1: own} = identity.keys
  /** What the browser brought to the app: the attempt, and what was signed for it. */
  const handed = (link) => {
    const [, scheme, attempt, signed] = link.match(/^([^:]+):\/account\/done\?attempt=([^&]+)&signed=([^&]+)$/)
    assert.equal(scheme, nativeSignIn.scheme)
    return {attempt, signed: parseFragment(signed)}
  }
  const allowed = (page) => page.prompts.map(({assert: {allow}}) => allow?.map(b64))
  const refuses = () => Promise.reject(Object.assign(new Error("closed"), {name: "NotAllowedError"}))
  /** The account of the page's passkey as this browser remembers it. */
  const remembers = ({identifier, env}) => remembered(env.storage).keep({identifier, key: own})
  const offers = (page) => ["who", "other-way", "new-way", "phone-way"].filter((id) => !page.at(id).hidden)

  test("a passkey says who somebody is and then signs the app's key onto their account, whole: the app is handed it, and the page writes nothing", async () => {
    const page = await openedByApp(asks(offered))
    assert.deepEqual([page.shown(), page.prompts, page.at("return").hidden, page.went], [["ask"], [], true, []], "nothing is done for a page that was only opened")
    const said = []
    const {assert: real} = page.passkey
    const names = []
    page.passkey.assert = (options) => {
      said.push(page.at("touch").hidden ? "" : page.at("touch").textContent)
      names.push(page.at("who").hidden ? null : page.at("who-name").textContent)
      return real.call(page.passkey, options)
    }
    assert.deepEqual(await page.press(), [["signed"], "", 1])
    assert.deepEqual(names, [null, called(page.identifier, "alice")], "whose account it is stands there before anything is added to it")
    assert.deepEqual(said, ["First: who you are.", `Once more: this lets the CYFR app into the account ${called(page.identifier, "alice")}.`], "each touch says before it what it is for")
    assert.deepEqual([page.at("touch").hidden, allowed(page)], [true, [undefined, [own.credential_id]]])
    assert.equal(b64(page.prompts[0].assert.challenge), b64(await asked({attempt: ATTEMPT, device: offered})), "the first signs that it was used for this, and no challenge of anybody else's")
    assert.deepEqual([page.env.wire.posts, (await page.keys()).length], [[], 1])
    const {attempt, signed: {account, entry, ...more}} = handed(page.went[0])
    assert.deepEqual([attempt, account, more], [ATTEMPT, page.identifier, {}])
    assert.deepEqual([entry.kind, entry.signer], ["add_key", own.kid])
    await (await here(page.env)).directory.append(account, entry)
    assert.deepEqual((await page.keys())[1], {kid: offered.kid, alg: "ed25519", kind: "device", pub: offered.public}, "the account service takes it from the app as it is")
  })

  test("what was signed is where the browser takes it and nowhere else: in no text, no address and no storage, and the second way to the app is a button", async () => {
    const page = await openedByApp(asks(offered))
    const kept = []
    const {setItem} = page.env.storage
    page.env.storage.setItem = (key, value) => (kept.push(value), setItem(key, value))
    await page.press()
    const [link] = page.went
    const {entry: {sig}} = handed(link).signed
    const parts = [link.split("signed=")[1], ...Object.values(sig)]
    assert.deepEqual(parts.flatMap((part) => page.doc.written(part)), [])
    assert.ok(parts.every((part) => !JSON.stringify([kept, page.addresses]).includes(part)))
    assert.deepEqual(page.addresses, ["device"], "loaded again, or found in the browser's history, it asks nobody anything")
    assert.deepEqual([page.at("return").hidden, page.doc.activeElement === page.at("signed").heading], [false, true], "the keyboard is on what is only read, whatever key is held")
    await page.at("return").click()
    assert.deepEqual(page.went, [link, link], "a browser may have held back the first")
    const html = readFileSync(new URL("../src/device.html", import.meta.url), "utf8")
    assert.match(html, /<button type="button"[^>]* id="return"/, "a browser shows where a link leads as the pointer is on it")
    assert.match(html, /There is nothing here to copy or to send to anyone\./)
  })

  // Chrome on Linux asks to open "xdg-open" where no program is there for the link, and that may hand it to a browser that shows it.
  // A Chromium that is a Snap or a Flatpak asks so where the app is there too.
  test("whoever is asked by their browser is told to go by whether they have the app, under what they press, and once something was signed", async () => {
    for (const name of ["device", "sign"]) {
      const html = readFileSync(new URL(`../src/${name}.html`, import.meta.url), "utf8")
      assert.ok(html.indexOf('id="opens"') > html.indexOf('id="return"'), "the browser's question lies over what stands above it")
    }
    const page = await openedByApp(asks(offered))
    assert.equal(page.at("opens").hidden, true)
    await page.press()
    assert.deepEqual([page.at("opens").hidden, page.at("opens").textContent], [false, "If you have the app, let your browser open it. On Linux it may ask about “xdg-open” instead of CYFR. If the app is not on this computer, press Cancel."])
    assert.equal((await openedByApp(asks(offered, {expires_at: 1790000000000}))).at("opens").hidden, true, "nothing is handed over by one that is late")
  })

  test("who alone is to go on is said over what they press, whoever is there", async () => {
    const html = readFileSync(new URL("../src/device.html", import.meta.url), "utf8")
    const [, section] = html.match(/<section id="ask" hidden>([\s\S]*?)<\/section>/)
    const care = "This lets the CYFR app into your account. Go on only if you are signing in to it <strong>on this computer</strong> and it brought you here. If anything or anyone else did, close this page."
    assert.ok(section.includes(care) && section.indexOf(care) < section.search(/<(button|a)\b/))
    const letsIn = readFileSync(new URL("../src/sign.html", import.meta.url), "utf8").match(/<section id="ask" hidden>([\s\S]*?)<\/section>/)[1]
    const same = "Go on only if you are confirming this in the CYFR app <strong>on this computer</strong> and it brought you here. If anything or anyone else did, close this page."
    assert.ok(letsIn.includes(same) && letsIn.indexOf(same) < letsIn.search(/<(button|a)\b/))
    for (const id of ["name", "code"]) assert.ok(!section.includes(`id="${id}"`), "whoever wrote the link would have written it")
  })

  test("in a browser that remembers the account one touch signs it in, by its passkey and no other, and the page says whose it is", async () => {
    const page = await openedByApp(asks(offered), {prepare: remembers})
    assert.deepEqual([offers(page), page.at("who-name").textContent], [["who", "other-way"], called(page.identifier, "alice")], "as the CYFR app writes it")
    assert.deepEqual(await page.press(), [["signed"], "", 1])
    assert.deepEqual(allowed(page), [[own.credential_id]])
    const {account, entry} = handed(page.went[0]).signed
    assert.deepEqual([account, entry.key.kid], [page.identifier, offered.kid])
  })

  test("a name that does not come holds the page up for a second and no longer, and is put in once it is there, where its account still is", async (t) => {
    const account = await accountWithPasskey(world())
    for (const left of [false, true]) {
      const storage = memoryStorage()
      remembers({identifier: account.identifier, env: {storage}})
      const doc = documentFor("device")
      const shown = () => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
      const who = () => doc.getElementById("who-name").textContent
      let comes = null
      const fetch = (url, init) => (url.includes("/v1/identities/") ? new Promise((answer) => (comes = () => answer(account.env.fetch(url, init)))) : account.env.fetch(url, init))
      t.mock.timers.enable({apis: ["setTimeout"]})
      const opened = deviceRun(doc, {...account.env, storage, fetch, location: {hash: `#${asks(offered)}`}})
      while (!comes) await settled()
      t.mock.timers.tick(999)
      await settled()
      assert.deepEqual(shown(), ["opening"])
      t.mock.timers.tick(1)
      await opened
      t.mock.timers.reset()
      const nameless = `(…${account.identifier.slice(-8)})`
      assert.deepEqual([shown(), who()], [["ask"], nameless])
      if (left) await doc.getElementById("other").click()
      comes()
      if (!left) await until(() => who() !== nameless)
      for (let i = 0; i < 20; i++) await settled()
      assert.equal(who(), left ? nameless : called(account.identifier, "alice"))
    }
  })

  test("a sign-in is remembered for the next one, in this browser and by what the account's log has anyway", async () => {
    const storage = memoryStorage()
    const page = await openedByApp(asks(offered), {storage})
    await page.press()
    assert.deepEqual(remembered(storage).account(), {identifier: page.identifier, key: {credential_id: own.credential_id}})
    assert.equal(storage.length, 1)
    const again = await openedByApp(asks(held), {storage, prepare: ({env, identifier}) => assert.equal(identifier.length, page.identifier.length) ?? remembers({env, identifier})})
    await again.press()
    assert.equal(again.prompts.length, 1)
  })

  test("who is remembered is read from what this browser keeps, by the page as it is loaded", async () => {
    const storage = memoryStorage()
    const net = world()
    const {identifier} = await accountWithPasskey(net)
    remembers({identifier, env: {storage}})
    const doc = Object.assign(documentFor("device"), {body: {dataset: {page: "device"}, hidden: false}})
    globalThis.document = doc
    globalThis.window = {location: {origin: ORIGIN, hostname: RP_ID, hash: `#${asks(offered, {expires_at: Date.now() + 60_000})}`}, localStorage: storage, fetch: net.fetch, addEventListener: () => {}, setTimeout: () => {}}
    try {
      await import("../src/main.js?load=whose-storage")
      await until(() => !doc.getElementById("ask").hidden)
      assert.match(doc.getElementById("who-name").textContent, /^@alice /)
    } finally {
      delete globalThis.window
      delete globalThis.document
    }
  })

  test("a name that the account service does not say now is not made up: the end of the account's ID stands there", async () => {
    const page = await openedByApp(asks(offered), {prepare: (account) => (remembers(account), account.env.fetch = ((fetch) => (url, init) => (url.includes("/v1/identities/") ? Promise.reject(new TypeError("network")) : fetch(url, init)))(account.env.fetch))})
    assert.equal(page.at("who-name").textContent, `(…${page.identifier.slice(-8)})`)
    assert.deepEqual((await page.press())[0], ["signed"])
  })

  test("where the account lists a key of the app's, one touch says that the passkey was used, for this sign-in and its key alone", async () => {
    for (const prepare of [() => {}, remembers]) {
      for (const [what, text] of [["the key it holds", asks(held, {known: offered.kid})], ["the key it offers", asks(offered)]]) {
        const page = await openedByApp(text, {prepare: async (account) => (await withDevice(account.env), prepare(account))})
        assert.deepEqual(await page.press(), [["signed"], "", 1], what)
        const {signed: {proof, ...more}} = handed(page.went[0])
        assert.deepEqual([page.prompts.length, more, proof.challenge, proof.identifier, proof.credential_id], [1, {}, ATTEMPT, page.identifier, own.credential_id], what)
        const parts = Object.fromEntries(["authenticator_data", "client_data", "signature"].map((part) => [part, unb64(proof[part], 1, 16384)]))
        const key = what === "the key it offers" ? offered : held
        assert.equal(await verifyAssertion(parts, unb64(own.public, 65), await asked({attempt: ATTEMPT, device: key}), ORIGIN, RP_ID), "ok", what)
      }
    }
    for (const [what, known] of [["one it holds that this account does not list", held.kid], ["one that is no device's", own.kid]]) {
      const page = await openedByApp(asks(offered, {known}))
      await page.press()
      assert.equal(handed(page.went[0]).signed.entry?.key.kid, offered.kid, what)
    }
  })

  // Another account's passkey may be the one on hand, and the page named this one.
  test("where the account lists the remembered passkey no more nothing is signed, and the page says so, forgets that one, and takes whoever is there at the next press", async () => {
    const gone = identity.keys.passkey_2
    const page = await openedByApp(asks(offered), {prepare: ({identifier, env}) => remembered(env.storage).keep({identifier, key: gone})})
    const named = called(page.identifier, "alice")
    assert.deepEqual([offers(page), page.at("who-name").textContent], [["who", "other-way"], named])
    assert.deepEqual(await page.press(), [["ask"], `The passkey this browser knew for ${named} is no longer on that account. Press “Use your passkey” again, and choose the one you use now.`, 0])
    assert.deepEqual([page.prompts, page.env.storage.length, offers(page)], [[], 0, ["new-way", "phone-way"]])
    assert.deepEqual(await page.press(), [["signed"], "", 1])
    assert.deepEqual(allowed(page), [undefined, [own.credential_id]], "as in a browser that remembers nobody")
    assert.equal(remembered(page.env.storage).account().key.credential_id, own.credential_id)
  })

  test("what another tab wrote since is not forgotten: another account, or the same one's new passkey", async () => {
    const gone = identity.keys.passkey_2
    for (const by of ["use-passkey", "other"]) {
      for (const since of [{identifier: `per_${"2".repeat(64)}`, key: own}, null]) {
        const page = await openedByApp(asks(offered), {prepare: ({identifier, env}) => remembered(env.storage).keep({identifier, key: gone})})
        const now = since ?? {identifier: page.identifier, key: own}
        remembered(page.env.storage).keep(now)
        await page.press(by)
        assert.deepEqual(remembered(page.env.storage).account(), {identifier: now.identifier, key: {credential_id: own.credential_id}}, by)
      }
    }
  })

  // None of these is signed by anybody: a copy that is behind says "not found" of an account that is there.
  test("an account service that does not have the account, calls it gone or gives no answer takes nothing from what is remembered", async () => {
    const answers = [[404, '{"error":"not_found"}', "This account is not known here."], [410, '{"error":"gone"}', "This account no longer exists."], [503, "", "CYFR couldn't answer just now. Try again in a moment."]]
    for (const [status, text, says] of answers) {
      const page = await openedByApp(asks(offered), {prepare: (account) => {
        remembers(account)
        const {fetch} = account.env
        account.env.fetch = (url, init) => (url.includes("/directory/v1/") ? Promise.resolve({status, headers: new Headers(), text: async () => text}) : fetch(url, init))
      }})
      const before = page.env.storage.getItem("cyfr-account")
      assert.deepEqual([await page.press(), page.prompts], [[["ask"], says, 0], []], String(status))
      assert.deepEqual([page.env.storage.getItem("cyfr-account"), offers(page)], [before, ["who", "other-way"]], "and whoever is somebody else can say so")
    }
  })

  test("whoever is somebody else says so, and the page is as it is for anybody", async () => {
    const page = await openedByApp(asks(offered), {prepare: remembers})
    await page.at("other").click()
    assert.deepEqual([offers(page), page.env.storage.length, page.doc.activeElement === page.at("ask-title")], [["new-way", "phone-way"], 0, true], "the keyboard is on what is only read, whatever key is held")
    assert.deepEqual((await page.press())[0], ["signed"])
    assert.equal(allowed(page)[0], undefined, "any passkey may answer")
  })

  test("a browser that keeps nothing, or keeps what is no account, names nobody and signs in with two touches", async () => {
    const throws = () => {
      throw new Error("denied")
    }
    const holding = (text) => Object.assign(memoryStorage(), {getItem: () => text})
    const identifier = `per_${"1".repeat(64)}`
    for (const storage of [null, {getItem: throws, setItem: throws, removeItem: throws}, ...["", "null", "7", "{}", JSON.stringify({identifier: "alice", key: {credential_id: "AA"}}), JSON.stringify({identifier, key: {credential_id: "!"}}), JSON.stringify({identifier})].map(holding)]) {
      assert.equal(remembered(storage).account(), null)
      const page = await openedByApp(asks(offered), {storage})
      assert.deepEqual([offers(page), await page.press(), page.prompts.length], [["new-way", "phone-way"], [["signed"], "", 1], 2])
    }
  })

  test("a touch that was refused asks no more than what is left, and the page says who is there by then", async () => {
    const page = await openedByApp(asks(offered))
    const {assert: real} = page.passkey
    page.passkey.assert = refuses
    assert.deepEqual(await page.press(), [["ask"], NONE_YET, 0], "whoever has no @name is told that it comes first")
    let nth = 0
    page.passkey.assert = (options) => (++nth === 2 ? refuses() : real.call(page.passkey, options))
    assert.deepEqual(await page.press(), [["ask"], "The passkey was not used. Try again.", 0])
    assert.deepEqual([offers(page), page.at("touch").hidden], [["who", "other-way"], true])
    page.prompts.length = 0
    assert.deepEqual([await page.press(), allowed(page)], [[["signed"], "", 1], [[own.credential_id]]])
  })

  test("an app that has an account offers no new @name, which it would not take, and names nobody else that this browser remembers", async () => {
    const other = {identifier: `per_${"1".repeat(64)}`, key: {credential_id: own.credential_id}}
    const page = await openedByApp((identifier) => asks(offered, {account: identifier}), {prepare: ({env}) => remembered(env.storage).keep(other)})
    assert.deepEqual([offers(page), page.at("who-name").textContent], [["phone-way"], ""])
    const {assert: real} = page.passkey
    page.passkey.assert = refuses
    assert.equal((await page.press())[1], NONE_PICKED, "nor do its words")
    assert.deepEqual(remembered(page.env.storage).account(), other)
    page.passkey.assert = real
    assert.deepEqual((await page.press())[0], ["signed"])
    const same = await openedByApp((identifier) => asks(offered, {account: identifier}), {prepare: remembers})
    assert.deepEqual([offers(same), (await same.press())[0], same.prompts.length], [["who", "other-way"], ["signed"], 1])
  })

  test("an app that has an account is signed in to that one alone: any other passkey is refused before it signs, and the page says whose the app is", async () => {
    const page = await openedByApp(asks(offered, {account: `per_${"1".repeat(64)}`}))
    for (const [name, prepare, whose] of [["one with a name", () => page.net.handles.set("bob", `per_${"1".repeat(64)}`), "@bob"], ["one whose name nobody says", () => page.net.refuseOnce("/v1/identities/", 60), "another account"]]) {
      prepare()
      page.prompts.length = 0
      assert.deepEqual(await page.press(), [["ask"], `The CYFR app belongs to ${whose}. Use a passkey of that account, or choose “Use another account” in the app.`, 0], name)
      assert.deepEqual([page.prompts.length, page.env.storage.length], [1, 0], name)
    }
  })

  test("past the time of the request the page asks nothing and hands over nothing, and leads back to begin again", async () => {
    const none = `${nativeSignIn.scheme}:/account/none?attempt=${ATTEMPT}`
    const ENDS = 1790000600000
    const over = async (page) => {
      assert.deepEqual([page.shown(), page.went, page.at("return").hidden, page.addresses], [["over"], [], false, ["device"]])
      await page.at("return").click()
      assert.deepEqual(page.went, [none])
    }
    await over(await openedByApp(asks(offered, {expires_at: 1790000000000})))
    const waits = await openedByApp(asks(offered))
    waits.env.clock.now = ENDS
    await waits.press()
    await over(waits)
    assert.deepEqual(waits.prompts, [])
    // Its time ends while a prompt waits: the first, the second, and the only one.
    for (const [nth, prepare] of [[1, () => {}], [2, () => {}], [1, remembers], [1, ({env}) => withDevice(env)]]) {
      const page = await openedByApp(asks(offered), {prepare})
      const {assert: real} = page.passkey
      let prompts = 0
      page.passkey.assert = async (options) => {
        if (++prompts === nth) page.env.clock.now = ENDS
        return real.call(page.passkey, options)
      }
      await page.press()
      assert.equal(prompts, nth)
      await over(page)
    }
    // In its last millisecond it is taken.
    const last = await openedByApp(asks(offered))
    last.env.clock.now = ENDS - 1
    assert.deepEqual((await last.press())[0], ["signed"])
  })

  test("a link that ends later than one of the app's can is refused by each page that takes one, before it shows or asks anything", async () => {
    const env = environment(null, world())
    for (const [page, run, before] of [["device", deviceRun, ""], ["new", createdRun, "name=robin&device="], ["recover", recoveryRun, "device="]]) {
      for (const [over, says] of [[1, "The CYFR app did not just make this link. Start again in the app. If you did not start there, close this page."], [0, null]]) {
        const doc = documentFor(page)
        const text = asks(offered, {expires_at: env.now() + 900_000 + over})
        await run(doc, {...env, location: {hash: `#${before}${text}`}, navigate: () => assert.fail("navigated"), readdress: () => {}})
        const shown = doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
        if (says) assert.deepEqual([shown, doc.getElementById("refused-text").textContent], [["refused"], says], page)
        else assert.notDeepEqual(shown, ["refused"], `${page}: with all the room that clocks have`)
      }
    }
  })

  test("opened by no app the page says which one opens it, and a link that does not read is refused: neither has anything to press", async () => {
    const bad = "This link does not work here."
    const cases = {
      "": "The CYFR app opens this page when you sign in there.",
      [asks(offered, {code: "0000000000000000"})]: bad,
      [asks(offered, {name: "Laptop"})]: bad,
      [asks(offered, {return: "https://evil.example"})]: bad,
      "not a request": bad
    }
    for (const [text, said] of Object.entries(cases)) {
      const page = await openedByApp(text)
      assert.deepEqual([page.shown(), page.at("refused-text").textContent, page.went], [["refused"], said, []], text)
    }
  })

  // Who somebody is, is what their passkey proves (`namedByPasskey`): each page
  // says why one that proves nothing is refused, asks for no second signature,
  // shows none of the account and changes nothing of it.
  test("a passkey that does not prove whose account it is opens neither page", async () => {
    const replayed = await (await authenticator(identity.keys.passkey_1, null)).assert({challenge: new Uint8Array(32)})
    const other = await authenticator(identity.keys.passkey_2, null)
    const proving = {
      "the account's own": [(options, real) => real(options), null],
      "a passkey on no account": [async (options, real) => ({...(await real(options)), identifier: null}), "no_account"],
      "a passkey the account does not list": [async (options, _real, identifier) => ({...(await other.assert(options)), identifier}), "unknown_passkey"],
      "another challenge's, replayed": [async (_options, _real, identifier) => ({...replayed, identifier}), "not_proven"],
      "another passkey's signature": [async (options, _real, identifier) => ({...(await other.assert(options)), credentialId: replayed.credentialId, identifier}), "not_proven"],
      "no one verified": [async (options, real) => {
        const made = await real(options)
        const authenticatorData = made.authenticatorData.slice()
        authenticatorData[32] = 0x01
        return {...made, authenticatorData}
      }, "not_proven"]
    }
    const pages = {
      device: [deviceRun, "use-passkey", "signed", {hash: `#${asks(identity.keys.device_1)}`}],
      devices: [devicesRun, "open", "list", {hash: ""}]
    }
    for (const [page, [run, press, opens, location]] of Object.entries(pages)) {
      for (const [name, [prove, reason]] of Object.entries(proving)) {
        const net = world()
        const {env, passkey, identifier} = await accountWithPasskey(net)
        const real = passkey.assert.bind(passkey)
        let asked = 0
        // The first answer alone is forged: the next one would sign the change.
        passkey.assert = (options) => (asked++ === 0 ? prove(options, real, identifier) : real(options))
        const doc = documentFor(page)
        const went = []
        await run(doc, {...env, location, navigate: (url) => went.push(url)})
        await doc.getElementById(press).click()
        const at = `${page}: ${name}`
        assert.equal(doc.getElementById(opens).hidden, reason !== null, at)
        assert.equal(doc.getElementById("ask-error").textContent, reason === null ? "" : words(new Refusal(reason)), at)
        assert.equal(asked, reason === null && page === "device" ? 2 : 1, at)
        assert.deepEqual([went.length, net.logs.get(identifier).length], [reason === null && page === "device" ? 1 : 0, 2], at)
      }
    }
  })

  // A device's key once added a passkey, and that entry stays on the log.
  const spoiledAccount = async (net) => {
    const account = await accountWithPasskey(net)
    const {env, identifier} = account
    const place = await here(env)
    const {kid} = identity.keys.device_1
    const {device} = await readDevice(asks(identity.keys.device_1), env.now())
    await place.directory.append(identifier, await deviceAdded(env, await namedByPasskey(env, place.directory), device))
    const {state} = await place.directory.read(identifier)
    const own = await passkeyAdded({pub: unb64(identity.keys.passkey_2.public, 65), credentialId: unb64(identity.keys.passkey_2.credential_id, 1, 1023)})
    const entry = await signWith(next(state, "add_key", own, {at: env.now(), signer: kid}), await ed25519Key(unb64(identity.keys.device_1.seed, 32)))
    await assert.rejects(place.directory.append(identifier, entry), {reason: "unverified"}, "no directory takes it now")
    net.logs.get(identifier).push(entry)
    return {...account, place}
  }
  const SPOILED = "This account was changed by a device alone, so it cannot be used as it is. Use your recovery code and replace everything."

  test("an account that a device's key changed is told so on each page, with what mends it, and one that is broken otherwise is not sent to its code", async () => {
    const pages = {
      devices: [devicesRun, "open", ""],
      publishing: [publishingRun, "open", ""],
      device: [deviceRun, "use-passkey", `#${asks(identity.keys.device_2)}`]
    }
    for (const [page, [run, press, hash]] of Object.entries(pages)) {
      const net = world()
      const {env, identifier} = await spoiledAccount(net)
      const doc = documentFor(page)
      await run(doc, {...env, location: {hash}, leaving: () => {}})
      const said = async () => (await doc.getElementById(press).click(), doc.getElementById("ask-error").textContent)
      assert.equal(await said(), SPOILED, page)
      net.logs.get(identifier).at(-1).sig = net.logs.get(identifier)[0].sig
      assert.equal(await said(), "This account cannot be used here: its list of keys does not check out.", page)
    }
  })

  test("the recovery code mends an account that a device's key changed, by replacing everything and by nothing else", async () => {
    for (const asked of [false, true]) {
      const net = world()
      const {env, code, identifier, place, passkey} = await spoiledAccount(net)
      const doc = documentFor("recover")
      const at = (id) => doc.getElementById(id)
      const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
      await recoveryRun(doc, {...env, now: () => now, location: {hash: asked ? `#request=${signIn.fragments.requests.sign_in}` : ""}})
      at("code-input").value = code
      await at("enter-code").click()
      assert.deepEqual([at("account").hidden, at("listed").hidden, at("adding").hidden, at("codes").hidden], [false, true, true, true])
      assert.match(at("spoiled").textContent, /^This account was changed by a device alone, .* Replace everything, and it can be used again\.$/)

      // The directory takes no other change, whoever signs it, and the page asks for none.
      const recovery = await Recovery.open(env, place, code)
      const {key: another} = await recovery.drawCode()
      const before = net.logs.get(identifier).length
      for (const change of [() => recovery.addPasskey(), () => recovery.addCode(another), () => recovery.removeKey(identity.keys.device_1.kid)]) await assert.rejects(change(), {reason: "spoiled"})
      for (const [kind, own] of [["add_recovery", {recovery: [...recovery.state.recovery, another.pubText]}], ["remove_key", {kid: identity.keys.device_1.kid}]]) {
        await assert.rejects(place.directory.append(identifier, await recovery.sign(kind, own)), {reason: "unverified"}, kind)
      }
      assert.equal(net.logs.get(identifier).length, before)

      await presses(at, "replace")
      await at("saved").click()
      await until(() => net.logs.get(identifier).length > before && (asked ? !at("make").hidden : at("spoiled").hidden))
      const {state, spoiled} = await place.directory.read(identifier)
      assert.deepEqual([state.keys, state.recovery.length, spoiled], [[], 1, false], "no key that the device added is left")
      const shown = asked ? "make" : "account"
      assert.equal(at(shown).hidden, false)
      if (!asked) assert.deepEqual([at("spoiled").hidden, at("adding").hidden], [true, false])
      if (asked) {
        const {create} = passkey
        passkey.create = async () => {
          throw Object.assign(new Error("closed"), {name: "NotAllowedError"})
        }
        await at("make-passkey").click()
        assert.deepEqual([at("make").hidden, at("added").hidden], [false, true], "a passkey that was not made is not said to be added")
        passkey.create = create
      }
      await at(asked ? "make-passkey" : "add-passkey").click()
      assert.deepEqual((await place.directory.read(identifier)).state.keys.map(({kid}) => kid), [identity.keys.passkey_1.kid])
      assert.equal((await namedByPasskey({...env, passkeys: passkey}, place.directory)).identifier, identifier)
    }
  })

  test("a page of another build, or of before there was a mark, says that it was changed, runs nothing, and loads again at a press", async () => {
    for (const [nth, mark] of [undefined, "", "0123456789abcdef"].entries()) {
      const doc = Object.assign(documentFor("device"), {body: {dataset: {page: "device"}, hidden: false}})
      const main = doc.querySelector("main")
      doc.querySelector = (what) => (what === "main" ? main : mark === undefined ? null : {content: mark})
      doc.getElementById = () => assert.fail("the page is run")
      let loads = 0
      globalThis.document = doc
      globalThis.window = {location: {origin: ORIGIN, hostname: RP_ID, hash: `#${asks(offered)}`, reload: () => loads++}, addEventListener: () => {}}
      try {
        await import(`../src/main.js?build=${nth}`)
        await settled()
        assert.deepEqual(main.children.map(({tag, textContent}) => [tag, textContent]), [["h1", "This page was changed meanwhile"], ["button", "Load it again"]])
        main.children[1].click()
        assert.equal(loads, 1)
      } finally {
        delete globalThis.window
        delete globalThis.document
      }
    }
  })

  test("another link opened in the same tab takes the last one's place: what is signed is for the new one's key", async () => {
    const net = world()
    const {passkey, identifier} = await accountWithPasskey(net)
    const link = (device) => `#${asks(device, {expires_at: Date.now() + 60_000})}`
    const heard = {}
    let doc
    let loads = 0
    // The tab: each load is the page's HTML and its script anew, over the
    // address as it is then.
    const load = async () => {
      doc = Object.assign(documentFor("device"), {body: {dataset: {page: "device"}, hidden: false}})
      globalThis.document = doc
      await import(`../src/main.js?load=${++loads}`)
      await until(() => !doc.getElementById("ask").hidden)
    }
    const went = []
    const location = {origin: ORIGIN, hostname: RP_ID, hash: link(offered), reload: () => (location.reloading = load()), replace: (url) => went.push(url)}
    const credentials = {
      async get({publicKey: {challenge, allowCredentials}}) {
        const made = await passkey.assert({challenge, allow: allowCredentials?.map(({id}) => id)})
        return {rawId: made.credentialId, response: {userHandle: userId(identifier), authenticatorData: made.authenticatorData, clientDataJSON: made.clientData, signature: made.signature}}
      }
    }
    const navigator = Object.getOwnPropertyDescriptor(globalThis, "navigator")
    Object.defineProperty(globalThis, "navigator", {value: {credentials}, configurable: true})
    globalThis.window = {location, history: {replaceState: () => {}}, localStorage: memoryStorage(), fetch: net.fetch, addEventListener: (type, then) => (heard[type] = then), setTimeout: () => {}}
    try {
      await load()
      const before = doc
      location.hash = link(held)
      heard.hashchange?.()
      assert.equal(before.body.hidden, true, "the last link's page is out of sight at once")
      await location.reloading
      await doc.getElementById("use-passkey").click()
      assert.equal(handed(went[0]).signed.entry.key.kid, held.kid)
    } finally {
      delete globalThis.window
      delete globalThis.document
      if (navigator) Object.defineProperty(globalThis, "navigator", navigator)
    }
  })

  test("lists the keys and removes another key with the passkey", async () => {
    const net = world()
    const {env, identifier} = await accountWithPasskey(net)
    const device = identity.keys.device_1
    await withDevice(env)

    const place = await here(env)
    const session = await namedByPasskey(env, place.directory)
    assert.deepEqual(
      listing(session, session.passkey.kid).map(({kind, kid, current}) => ({kind, kid, current})),
      [
        {kind: "passkey", kid: identity.keys.passkey_1.kid, current: true},
        {kind: "device", kid: device.kid, current: false}
      ]
    )
    assert.match(listing(session)[1].label, new RegExp(`^Device ${device.kid.slice(7, 23).match(/.{4}/g).join(" ")}, added `), "by its short code")
    await removing(env, place, session, device.kid)()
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
        return {status: 200, headers: new Headers(), text: async () => ""}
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

// device_1 on the account by its passkey's entry, as the CYFR app puts it there.
async function withDevice(env) {
  const {directory} = await here(env)
  const {device} = await readDevice(asks(identity.keys.device_1), env.now())
  const session = await namedByPasskey(env, directory)
  await directory.append(session.identifier, await deviceAdded(env, session, device))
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
    const press = () => doc.getElementById("add-passkey").click()
    // Remove on the row naming `kid`, then its own Remove.
    const removeRow = async (kid) => {
      const row = doc.getElementById("keys").children.find((li) => li["data-kid"] === kid)
      row.children[1].click()
      await row.children[2].click()
    }
    return {...account, passkeyEnv: account.env, env, browser, doc, press, removeRow, error: () => doc.getElementById("list-error").textContent}
  }
  const ceremonies = (browser) => browser.calls.map((call) => Object.keys(call)[0])
  const KEPT = "Press Add a passkey again to add the one you made."
  const NOT_ADDED =
    "A new passkey was made on your device but was not added to your account, so it signs in nowhere. Press Add a passkey to try again."

  test("the passkey in use signs the add_key of a new passkey shown as the account's name, which nobody types, and the list shows it by its maker", async () => {
    const net = world()
    const {browser, doc, identifier, env, press, error} = await opened(net)
    assert.equal(doc.getElementById("list").hidden, false)
    const asked = []
    for (const asks of ["create", "assert"]) {
      const answers = browser[asks]
      browser[asks] = (...given) => (asked.push([asks, doc.getElementById("add-note").textContent]), answers(...given))
    }
    await press()
    assert.equal(error(), "")

    const [create, sign] = browser.calls
    assert.deepEqual(create.create.userId, userId(identifier))
    assert.equal(create.create.name, "@alice")
    assert.deepEqual(sign.assert.allow.map(b64), [identity.keys.passkey_1.credential_id])
    assert.deepEqual(ceremonies(browser), ["create", "assert"])
    assert.deepEqual(asked, [["create", ""], ["assert", "Now confirm with the passkey in use."]], "what the second question is for is said as it comes, and not before")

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
    assert.match(rows[0], /^Passkey \(the passkey in use\), added \S/)
    assert.match(rows[1], /^Apple Passwords passkey, added \S/)
    assert.equal(doc.getElementById("add-note").hidden, true)
  })

  test("says whose the passkeys and devices are, and lists them where the registry does not say", async () => {
    for (const [prepare, whose] of [[() => {}, "@alice"], [(net) => net.handles.set("Not A Name", net.handles.get("alice")) && net.handles.delete("alice"), ""]]) {
      const net = world()
      const {doc} = await opened(net, {before: () => prepare(net)})
      await settled()
      assert.deepEqual([doc.getElementById("whose").textContent, doc.getElementById("whose").hidden], [whose, whose === ""])
      assert.deepEqual([doc.getElementById("list").hidden, doc.getElementById("keys").children.length], [false, 1])
    }
  })

  test("an account with no name has its passkey shown as its identifier, and so has one whose name does not read", async () => {
    for (const held of [[], ["Not A Name"]]) {
      const net = world()
      const {browser, press, error, identifier} = await opened(net)
      net.handles.clear()
      for (const name of held) net.handles.set(name, identifier)
      await press()
      assert.equal(error(), "")
      assert.equal(browser.calls[0].create.name, identifier)
    }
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
    await press()
    assert.equal(error(), "The passkey was not used. Try again.")
    assert.deepEqual(ceremonies(browser), ["create"])

    browser.create = create
    browser.assert = async (options) => {
      browser.calls.push({assert: options})
      throw refused()
    }
    browser.calls.length = 0
    await press()
    assert.equal(error(), NOT_ADDED)
    assert.deepEqual(ceremonies(browser), ["create", "assert"])
    assert.deepEqual(env.wire.posts, [])
    assert.equal(doc.getElementById("add-note").hidden, true, "nothing is kept from it")

    browser.assert = sign
    browser.calls.length = 0
    await press()
    assert.deepEqual(ceremonies(browser), ["create", "assert"])
    assert.equal(env.wire.posts.length, 1)
    assert.equal(error(), "")
  })

  test("after a lost append, the next press sends the same bytes once more with no ceremony", async () => {
    const net = world()
    const {browser, env, press, error, doc, identifier} = await opened(net)
    env.lose()
    await press()
    assert.match(error(), /could not be reached/)
    assert.equal(env.wire.posts.length, 1)
    assert.equal(doc.getElementById("add-note").textContent, KEPT)
    assert.equal(doc.getElementById("add-note").hidden, false)
    browser.calls.length = 0

    await press()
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
    env.wire.before = () => withDevice(account.passkeyEnv)
    await press()
    assert.equal(error(), NOT_ADDED)
    assert.equal(env.wire.posts.length, 1)
    const refusedBody = env.wire.posts[0]
    assert.equal(net.logs.get(identifier).length, 3, "only the device landed")
    assert.equal(doc.getElementById("add-note").hidden, true, "nothing is kept")

    browser.calls.length = 0
    await press()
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
    await press()
    assert.match(error(), /could not be reached/)
    assert.equal(env.wire.posts.length, 1)
    const prompts = browser.calls.length
    await press()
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
        await recovery.addPasskey()
      }
    })
    await press()
    assert.equal(error(), "You have a passkey there already. Choose another password manager, device or security key. If you have none, use your recovery code.")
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
    await press()
    assert.match(error(), /could not be reached/)
    assert.equal(doc.getElementById("add-note").textContent, KEPT)
    browser.calls.length = 0
    await press()
    assert.equal(error(), "")
    assert.deepEqual(browser.calls, [])
    assert.equal(env.wire.posts.length, 1)
    assert.equal(net.logs.get(identifier).filter((entry) => entry.key?.kid === identity.keys.passkey_2.kid).length, 1)
    assert.equal(doc.getElementById("add-note").hidden, true)
  })

  test("a removal whose answer was lost is finished by the next press with the same bytes and no other prompt", async () => {
    for (const lost of ["lose", "garble"]) {
      const net = world()
      const {env, identifier, passkey} = await accountWithPasskey(net)
      await withDevice(env)
      const wired = recordingPosts(env)
      const place = await here(wired)
      const removes = removing(wired, place, await namedByPasskey(wired, place.directory), identity.keys.device_1.kid)
      wired[lost]()
      await assert.rejects(removes())
      const prompts = passkey.calls.length
      await removes()
      assert.deepEqual([passkey.calls.length, new Set(wired.wire.posts).size, (await walk(net.logs.get(identifier))).state.keys.length], [prompts, 1, 1], lost)
    }
  })

  test("a device that is off the account by then is asked nothing about, and a passkey that is off it by then takes nothing off", async () => {
    const net = world()
    const {env, identifier, passkey} = await accountWithPasskey(net)
    await withDevice(env)
    const place = await here(env)
    const session = await namedByPasskey(env, place.directory)
    const {device_1: {kid}, passkey_1} = identity.keys
    const [first, second] = [removing(env, place, session, kid), removing(env, place, session, kid)]
    await first()
    const prompts = passkey.calls.length
    assert.deepEqual([(await second()).state.keys.length, passkey.calls.length], [1, prompts])
    const other = await generatedPasskey()
    const added = await passkeyAdded({pub: unb64(other.public, 65), credentialId: unb64(other.credential_id, 1, 1023)})
    const {state} = await place.directory.read(identifier)
    await place.directory.append(identifier, await signedByPasskey(env, session, next(state, "add_key", added, {at: env.now(), signer: passkey_1.kid})))
    const theirs = {...env, passkeys: await authenticator(other, identifier)}
    await removing(theirs, place, await namedByPasskey(theirs, place.directory), passkey_1.kid)()
    const [asked, entries] = [passkey.calls.length, net.logs.get(identifier).length]
    await assert.rejects(removing(env, place, session, other.kid)(), {reason: "unknown_passkey"})
    assert.deepEqual([passkey.calls.length, net.logs.get(identifier).length], [asked, entries])
  })

  test("a removal the person cancels leaves a kept addition and its note, and the addition is tried again with no ceremony", async () => {
    const net = world()
    const {browser, env, press, error, doc, removeRow} = await opened(net, {before: ({env}) => withDevice(env)})
    env.lose()
    await press()
    assert.equal(doc.getElementById("add-note").textContent, KEPT)
    const sign = browser.assert
    browser.assert = async () => {
      throw Object.assign(new Error("not allowed"), {name: "NotAllowedError"})
    }
    await removeRow(identity.keys.device_1.kid)
    assert.equal(error(), "The passkey was not used. Try again.")
    assert.equal(doc.getElementById("add-note").textContent, KEPT)
    assert.equal(doc.getElementById("add-note").hidden, false)
    browser.assert = sign
    browser.calls.length = 0
    await press()
    assert.equal(error(), "")
    assert.deepEqual(browser.calls, [])
    assert.deepEqual(env.wire.posts, [env.wire.posts[0], env.wire.posts[0]])
  })

  test("a removal that lands overtakes a kept addition that had not: its next try is refused and dropped, never a second copy", async () => {
    const net = world()
    const {browser, env, press, error, doc, removeRow, identifier} = await opened(net, {before: ({env}) => withDevice(env)})
    env.lose()
    await press()
    const addition = env.wire.posts[0]
    await removeRow(identity.keys.device_1.kid)
    assert.equal(error(), "")
    browser.calls.length = 0
    await press()
    assert.equal(error(), NOT_ADDED)
    assert.deepEqual(browser.calls, [], "the kept addition was tried, with no ceremony")
    assert.equal(env.wire.posts.filter((body) => body === addition).length, 2)
    assert.equal(doc.getElementById("add-note").hidden, true, "and dropped")
    const copies = () => net.logs.get(identifier).filter((entry) => entry.key?.kid === identity.keys.passkey_2.kid).length
    assert.equal(copies(), 0)
    await press()
    assert.equal(error(), "")
    assert.equal(copies(), 1)
  })

  test("a removal that lands after a kept addition that had landed: the next try finds it, never a second copy", async () => {
    const net = world()
    const {browser, env, press, error, removeRow, identifier} = await opened(net, {wrap: failingReadAfterWrite, before: ({env}) => withDevice(env)})
    await press()
    assert.match(error(), /could not be reached/)
    const addition = env.wire.posts[0]
    await removeRow(identity.keys.device_1.kid)
    browser.calls.length = 0
    await press()
    assert.equal(error(), "")
    assert.deepEqual(browser.calls, [])
    assert.equal(env.wire.posts.filter((body) => body === addition).length, 1)
    assert.equal(net.logs.get(identifier).filter((entry) => entry.key?.kid === identity.keys.passkey_2.kid).length, 1)
  })

  test("neither page that adds a passkey to an account asks for its name, nor promises one on this device", () => {
    for (const page of ["devices", "recover"]) {
      const html = readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8")
      assert.doesNotMatch(html, /<input/, page)
      assert.doesNotMatch(html, /on this device or another/, page)
    }
  })
})

describe("a passkey is added while the registry says no account's name", () => {
  // Alice's account, a browser that makes one more passkey, and a registry that
  // answers nothing, or that it was asked too often.
  async function nameless(answers) {
    const net = world({policy: null})
    const account = await accountWithPasskey(net)
    const passkeys = await holdingAndMaking(account.identifier)
    const env = {...account.env, passkeys, fetch: (url, init) => (answers.down && url.includes("/v1/identities/") ? answers.down() : account.env.fetch(url, init))}
    const named = () => passkeys.calls.flatMap(({create}) => (create ? [create.name] : []))
    const listed = async () => (await walk(net.logs.get(account.identifier))).state.keys.some(({kid}) => kid === identity.keys.passkey_2.kid)
    return {...account, env, named, listed}
  }
  const DOWN = [
    () => Promise.reject(new TypeError("network")),
    () => ({status: 429, headers: new Headers({"Retry-After": "60"}), text: async () => JSON.stringify({errors: [{code: "RATE_LIMITED", message: "refused"}]})})
  ]

  test("on Your devices", async () => {
    for (const down of DOWN) {
      const {env, identifier, named, listed} = await nameless({down})
      const doc = documentFor("devices")
      await devicesRun(doc, env)
      await doc.getElementById("open").click()
      await doc.getElementById("add-passkey").click()
      assert.deepEqual([named(), await listed(), doc.getElementById("list-error").textContent], [[identifier], true, ""])
    }
  })

  test("with a recovery code, by itself and for an app, by the name as soon as the registry says it", async () => {
    for (const down of DOWN) {
      for (const [hash, press] of [["", "add-passkey"], [`#device=${asks(identity.keys.device_1)}`, "make-passkey"]]) {
        const answers = {down}
        const {env, code, identifier, named, listed} = await nameless(answers)
        const doc = documentFor("recover")
        await recoveryRun(doc, {...env, location: {hash}})
        doc.getElementById("code-input").value = code
        await doc.getElementById("enter-code").click()
        if (hash) {
          assert.equal(doc.getElementById("make-name").textContent, identifier)
          answers.down = null
        }
        await doc.getElementById(press).click()
        assert.deepEqual([named(), await listed()], [[hash ? "@alice" : identifier], true])
      }
    }
  })
})

describe("Your devices asks after the recovery code", () => {
  const WEEK = 7 * DAY
  const open = async (env) => {
    const doc = documentFor("devices")
    await devicesRun(doc, env)
    await doc.getElementById("open").click()
    const at = (id) => doc.getElementById(id)
    return {doc, at, there: () => ["code-question", "code-kept", "code-lost"].filter((id) => !at(id).hidden)}
  }

  test("once it is a week old, until it is answered, and again a week after another was made", async () => {
    const account = await accountWithPasskey(world())
    const {env} = account
    const made = env.clock.now
    env.clock.now = made + WEEK - 1
    assert.deepEqual((await open(env)).there(), [])
    env.clock.now = made + WEEK
    assert.deepEqual((await open(env)).there(), ["code-question"])
    for (const [key, says] of [["code-yes", "code-kept"], ["code-no", "code-lost"]]) {
      const page = await open(env)
      assert.deepEqual(page.there(), ["code-question"], "nobody answered yet")
      page.at(key).click()
      assert.deepEqual([page.there(), page.doc.activeElement], [[says], page.at(says)])
      assert.deepEqual((await open(env)).there(), [], "it was answered")
      assert.ok(!Array.from({length: env.storage.length}, (_, i) => env.storage.getItem(env.storage.key(i))).some((kept) => /yes|no\b|lost/.test(kept)), "what was answered is not kept")
      const recovery = await Recovery.open(env, await here(env), account.code)
      await recovery.addCode((await recovery.drawCode()).key)
      assert.deepEqual((await open(env)).there(), [], "a code that was just saved is not asked after")
      env.clock.now += WEEK
    }
  })

  test("with the account this browser remembers, and as long as that", async () => {
    const net = world({policy: null})
    const {env, identifier} = await accountWithPasskey(net)
    env.clock.now += WEEK
    const asks = async () => (await open(env)).there().length === 1
    const memory = remembered(env.storage)
    ;(await open(env)).at("code-yes").click()
    assert.deepEqual([env.storage.length, memory.account().identifier, await asks()], [1, identifier, false], "it is kept in the one thing there is")
    memory.keep({identifier, key: identity.keys.passkey_1})
    assert.equal(await asks(), false, "another sign-in of theirs leaves it")
    memory.forget({identifier, key: identity.keys.passkey_1})
    assert.equal(await asks(), true, "who says that they are somebody else takes it along")
    ;(await open(env)).at("code-no").click()
    memory.keep({identifier: `per_${"1".repeat(64)}`, key: identity.keys.passkey_2})
    assert.equal(await asks(), true, "and so does somebody else's sign-in")
  })

  test("without typing it, and whoever lost it reads what is so and what they can do", () => {
    const html = readFileSync(new URL("../src/devices.html", import.meta.url), "utf8")
    assert.doesNotMatch(html, /<(input|textarea)/)
    const lost = html.match(/<div id="code-lost" hidden>([\s\S]*?)<\/div>/)[1]
    for (const says of ["It can't be made again,</strong> not with a passkey", "Add a passkey on a second device.", "Whoever finds it can open your account.", "a passkey can't stop them"]) assert.ok(lost.includes(says), says)
  })
})

describe("a passkey removed elsewhere while a page holds it", () => {
  const shown = (doc) => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
  const REMOVED = "That passkey was removed. Use another one, or your recovery code."
  let broken = false

  // Alice's page, opened with her passkey, and what removes that passkey and
  // has the browser answer with Bob's from then on.
  async function opened(page, run) {
    const net = world({policy: null})
    const alice = await accountWithPasskey(net)
    const bob = await accountWithPasskey(net, "bob")
    await withDevice(alice.env)
    let answering = alice
    const asked = []
    const passkeys = {assert: (options) => (asked.push(options.allow ? "that one" : "any"), answering.passkey.assert(options))}
    const doc = documentFor(page)
    await run(doc, {...alice.env, passkeys, leaving: () => {}})
    const at = (id) => doc.getElementById(id)
    await at("open").click()
    assert.deepEqual(shown(doc), ["list"])
    const removes = async () => {
      const recovery = await Recovery.open(alice.env, await here(alice.env), alice.code)
      await recovery.removeKey(identity.keys.passkey_1.kid)
      answering = bob
    }
    return {doc, at, asked, removes, net}
  }

  test("Your devices asks for another, whatever was pressed, and lists that one's account", async () => {
    for (const press of [(at) => at("add-passkey").click(), (at) => (at("keys").children[1].children[1].click(), at("keys").children[1].children[2].click())]) {
      const {doc, at, asked, removes} = await opened("devices", devicesRun)
      await removes()
      await press(at)
      assert.deepEqual([shown(doc), at("ask-error").textContent, asked], [["ask"], REMOVED, ["any"]])
      await at("open").click()
      assert.deepEqual([shown(doc), at("keys").children.length, asked], [["list"], 1, ["any", "any"]])
      await until(() => at("whose").textContent === "@bob")
    }
  })

  test("Publishing keys asks for another, whatever was pressed, and lists that one's keys", async () => {
    const make = (at) => ((at("label").value = "laptop"), at("make-key").click())
    for (const press of [make, (at) => (at("keys").children[0].children[1].click(), at("keys").children[0].children[2].click())]) {
      const {doc, at, asked, removes, net} = await opened("publishing", publishingRun)
      await make(at)
      at("saved").click()
      await removes()
      await press(at)
      assert.deepEqual([shown(doc), at("ask-error").textContent, net.tokens.length], [["ask"], REMOVED, 1])
      asked.length = 0
      await at("open").click()
      assert.deepEqual([shown(doc), at("keys").children.length, at("namespace").value, asked], [["list"], 0, "bob", ["any", "that one"]])
    }
  })

  test("Publishing keys asks for another where the one picked is removed before it lists anything", async () => {
    const net = world({policy: null})
    const {env, passkey, code} = await accountWithPasskey(net)
    const recovery = await Recovery.open(env, await here(env), code)
    const doc = documentFor("publishing")
    const at = (id) => doc.getElementById(id)
    const asked = []
    const assert_ = async (options) => {
      asked.push(options.allow ? "that one" : "any")
      if (asked.length === 2) await recovery.removeKey(identity.keys.passkey_1.kid)
      return passkey.assert(options)
    }
    await publishingRun(doc, {...env, passkeys: {assert: assert_}, leaving: () => {}})
    await at("open").click()
    assert.deepEqual([shown(doc), at("ask-error").textContent], [["ask"], REMOVED])
    await at("open").click()
    assert.deepEqual(asked, ["any", "that one", "any"])
  })

  test("Publishing keys asks for another where the browser has the removed one no more, and keeps one that is only put away", async () => {
    const net = world({policy: null})
    const {env, passkey, code} = await accountWithPasskey(net)
    const recovery = await Recovery.open(env, await here(env), code)
    const doc = documentFor("publishing")
    const at = (id) => doc.getElementById(id)
    const asked = []
    const assert_ = async (options) => {
      asked.push(options.allow ? "that one" : "any")
      if (asked.length === 3) await recovery.removeKey(identity.keys.passkey_1.kid)
      if (options.allow) throw Object.assign(new Error("no"), {name: "NotAllowedError"})
      return passkey.assert(options)
    }
    await publishingRun(doc, {...env, passkeys: {assert: assert_}, leaving: () => {}})
    for (const says of ["The passkey was not used. Try again.", REMOVED]) {
      await at("open").click()
      assert.deepEqual([shown(doc), at("ask-error").textContent], [["ask"], says])
    }
    await at("open").click()
    assert.deepEqual(asked, ["any", "that one", "that one", "any"])
  })

  test("a signature the registry refuses while the passkey is listed keeps it", async () => {
    const {doc, at, asked} = await opened("publishing", (doc, env) => publishingRun(doc, {...env, fetch: (url, init) => (broken && url.includes("/v1/tokens/") ? {status: 401, headers: new Headers(), text: async () => JSON.stringify({errors: [{code: "BAD_SIGNATURE", message: "refused"}]})} : env.fetch(url, init))}))
    broken = true
    at("label").value = "laptop"
    await at("make-key").click()
    broken = false
    assert.deepEqual([shown(doc), at("list-error").textContent], [["list"], "Something went wrong. Try again."])
    await at("make-key").click()
    assert.deepEqual([shown(doc), asked], [["made"], ["any", "that one", "that one", "that one"]])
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
    const unsaved = await recovery.drawCode()
    await recovery.addCode(second.key)
    assert.equal(recovery.state.recovery.length, 2)
    assert.ok(await Recovery.open(env, place, second.code), "the second code recovers too")
    await assert.rejects(Recovery.open(env, place, unsaved.code), {reason: "code_replaced"}, "one drawn after it is on no account")

    const replacement = await recovery.drawCode()
    net.lose(`/directory/v1/${identifier}/append`)
    await assert.rejects(recovery.replace(replacement.key), Unreachable)
    await recovery.submit()
    assert.equal(recovery.state.recovery.length, 1)
    await assert.rejects(Recovery.open(env, place, code), {reason: "code_replaced"})
    const fresh = await Recovery.open(env, place, replacement.code)
    assert.equal(fresh.identifier, identifier)
  })

  test("adds a passkey shown as the account's own name, which the registry answers", async () => {
    const net = world()
    const {env, passkey, code, identifier} = await accountWithPasskey(net)
    const place = await here(env)
    const recovery = await Recovery.open(env, place, code)
    await recovery.removeKey(identity.keys.passkey_1.kid)
    net.handles.set("bob", "per_" + "1".repeat(64))
    passkey.calls.length = 0
    await recovery.addPasskey()
    const {state} = await walk(net.logs.get(identifier))
    assert.equal(state.keys[0].credential_id, identity.keys.passkey_1.credential_id)
    assert.equal(passkey.calls[0].create.name, "@alice")
  })

  test("an entry the account service refuses is dropped, and Try again is not offered for it", async () => {
    const net = world()
    const account = await accountWithPasskey(net)
    const env = recordingPosts({...account.env})
    env.wire.before = () => withDevice(account.env)
    const doc = documentFor("recover")
    await recoveryRun(doc, env)
    doc.getElementById("code-input").value = account.code
    await doc.getElementById("enter-code").click()
    doc.getElementById("keys").children[0].children[1].click()
    await doc.getElementById("keys").children[0].children[2].click()
    assert.equal(doc.getElementById("account-error").textContent, "Your account changed meanwhile. Start again.")
    assert.equal(doc.getElementById("retry").hidden, true)
    assert.equal(env.wire.posts.length, 1)
    const kids = () => doc.getElementById("keys").children.map((row) => row["data-kid"])
    assert.deepEqual(kids(), [identity.keys.passkey_1.kid, identity.keys.device_1.kid], "the list is the account's as it now is")
    doc.getElementById("keys").children[0].children[1].click()
    await doc.getElementById("keys").children[0].children[2].click()
    assert.equal(doc.getElementById("account-error").textContent, "")
    assert.deepEqual(kids(), [identity.keys.device_1.kid], "and the next press works")
  })

  test("a change another tab made is under the next one: a key removed there is gone here, and a code added there is kept", async () => {
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const place = await here(env)
    const recovery = await Recovery.open(env, place, code)
    const other = await Recovery.open(env, place, code)
    await withDevice(env)
    await other.addCode((await other.drawCode()).key)
    await other.removeKey(identity.keys.passkey_1.kid)
    const length = net.logs.get(identifier).length
    await recovery.removeKey(identity.keys.passkey_1.kid)
    assert.equal(net.logs.get(identifier).length, length, "nothing to remove")
    await recovery.addCode((await recovery.drawCode()).key)
    assert.equal(recovery.state.recovery.length, 3)
  })

  test("two keys that would read alike end with their short codes, in the row and in the question, and the others do not", async () => {
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const place = await here(env)
    const third = await generatedPasskey()
    env.clock.now += 120000
    for (const key of [identity.keys.passkey_2, third]) {
      const recovery = await Recovery.open({...env, passkeys: await authenticator(key, identifier)}, place, code)
      await recovery.addPasskey()
      env.clock.now += 1000
    }
    const doc = documentFor("recover")
    await recoveryRun(doc, env)
    doc.getElementById("code-input").value = code
    await doc.getElementById("enter-code").click()
    const rows = doc.getElementById("keys").children
    const [first, ...alike] = rows.map((row) => row.children[0].textContent)
    assert.match(first, /^Passkey, added [^()]+$/)
    const short = [identity.keys.passkey_2.kid, third.kid].map((kid) => kid.slice(7, 23).match(/.{4}/g).join(" "))
    assert.deepEqual(alike.map((label) => label.match(/^Passkey, added .* \(([0-9a-f ]{19})\)$/)?.[1]), short)
    rows[1].children[1].click()
    assert.equal(rows[1].children[1].textContent, `Remove ${alike[0]}? It stops working at every CYFR, usually within five minutes. So does every browser it signed in and every device it let in. In a browser of your own, sign in again. On a device of your own, confirm with a passkey again in the CYFR app.`)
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
    await recovery.addPasskey()
    const added = net.logs.get(identifier).at(-1)
    assert.equal(added.key.kid, identity.keys.passkey_2.kid)
    assert.equal(added.aaguid, APPLE)
  })
})

// The pages' DOM as their HTML declares it: every element with an id,
// enough of each for `run` to wire it and a test to click it. As in a
// browser, a disabled button hears no click and cannot hold the focus.
function documentFor(page) {
  class Element {
    #disabled = false
    get disabled() {
      return this.#disabled
    }
    set disabled(is) {
      this.#disabled = is
      if (is && doc.activeElement === this) doc.activeElement = null
    }
    /** Null off the screen, as a browser has it. */
    get offsetParent() {
      return this.hidden || this.section?.hidden ? null : this.section
    }
    focus() {
      doc.activeElement = this
    }
    contains(other) {
      return other === this || this.children.some((child) => child.contains?.(other))
    }
    querySelector(what) {
      return {h1: this.heading}[what] ?? null
    }
    getAttribute(name) {
      return this[name] ?? null
    }
    constructor(id = "", tag = undefined) {
      Object.assign(this, {id, tag, children: [], handlers: {}, dataset: {}, hidden: false, checked: false, textContent: "", value: ""})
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
    prepend(...children) {
      this.children.unshift(...children)
    }
    replaceChildren(...children) {
      this.children = children
    }
    addEventListener(event, handler) {
      this.handlers[event] = handler
    }
    click(event = {preventDefault() {}}) {
      if (!this.disabled) return this.handlers.click(event)
    }
  }
  const html = readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8")
  // An element starts hidden as its tag says, as a browser draws it, and
  // one holding text alone starts with that text.
  const elements = new Map(
    [...html.matchAll(/(<[^>]*\bid="([^"]+)"[^>]*>)(?:([^<]*)<\/)?/g)].map(([, tag, id, text = ""]) => [
      id,
      Object.assign(new Element(id), {hidden: /\shidden[\s>]/.test(tag), textContent: text})
    ])
  )
  const sections = [...html.matchAll(/<section id="([^"]+)"[\s\S]*?<\/section>/g)].map(([inner, id]) => {
    const section = elements.get(id)
    for (const [, held] of inner.matchAll(/\bid="([^"]+)"/g)) if (held !== id) elements.get(held).section = section
    const [, named, text] = inner.match(/<h1(?:[^>]*\bid="([^"]+)")?[^>]*>([\s\S]*?)<\/h1>/) ?? []
    section.heading = elements.get(named) ?? Object.assign(new Element("", "h1"), {section, textContent: text && [...text.matchAll(/(?:^|>)([^<]*)/g)].map(([, said]) => said).join("")})
    return section
  })
  const controls = [...html.matchAll(/<(?:button|input|select|textarea)\b[^>]*\bid="([^"]+)"/g)].map(([, id]) => elements.get(id))
  const made = (node) => (node.children ?? []).flatMap((child) => [...(child.tag === "button" ? [child] : []), ...made(child)])
  const heard = {}
  const single = {main: new Element("", "main"), 'meta[name="build"]': {content: html.match(/<meta name="build" content="([^"]*)">/)[1]}}
  const doc = {
    heard,
    title: html.match(/<title>([^<]*)<\/title>/)[1],
    querySelector: (what) => single[what] ?? null,
    activeElement: null,
    addEventListener: (event, handler) => (heard[event] = handler),
    getElementById: (id) => elements.get(id),
    querySelectorAll: (what = "main > section") => ({"main > section": sections, "main :is(button, input, select, textarea)": [...controls, ...[...elements.values()].flatMap(made)]})[what],
    createElement: (tag) => new Element("", tag),
    createTextNode: (textContent) => ({textContent}),
    /** The elements that hold `text`: as their own text, or in any attribute or property of theirs. */
    written: (text) => [...elements.values()].filter((it) => [...Object.values(it), ...Object.values(it.dataset)].some((held) => typeof held === "string" && held.includes(text))).map(({id}) => id)
  }
  return doc
}

// What a page shows in the element `id` and the facts under it, each its
// label and its lines as they were set: text in elements of their own.
function drawn(doc, id) {
  const cells = doc.getElementById(`${id}-facts`).children
  const facts = []
  for (let i = 0; i < cells.length; i += 2) {
    assert.deepEqual([cells[i].tag, cells[i + 1].tag, ...cells[i + 1].children.map(({tag}) => tag)].slice(0, 3), ["dt", "dd", "bdi"])
    facts.push([cells[i].textContent, cells[i + 1].children.map((line) => line.textContent)])
  }
  return {what: doc.getElementById(id).textContent, facts}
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
    const env = environment(passkey, net, {storage})
    env.clock.now += 10 * 60 * 1000
    const resumed = await Creation.open(env)
    await resumed.resume(resumed.attempts.list(), code)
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

  test("devices: a removal whose log read failed is sent again unchanged, without another passkey prompt", async () => {
    const net = world()
    const account = await accountWithPasskey(net)
    const device = identity.keys.device_1
    await withDevice(account.env)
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

// `env` whose directory answers no read of an account's log until `go()`.
function heldReads(env) {
  const {fetch} = env
  let go
  const gate = new Promise((resolve) => (go = resolve))
  env.fetch = async (url, init) => {
    if (init?.method !== "POST" && url.includes("/directory/v1/per_")) await gate
    return fetch(url, init)
  }
  return go
}

/** Presses the button `id` of the recovery page, and says yes to what it asks. */
async function presses(at, id) {
  await at(id).click()
  if (id === "replace") await at("replace-yes").click()
}

describe("the way back after a loss", () => {
  const opened = async () => {
    const net = world()
    const account = await accountWithPasskey(net)
    await withDevice(account.env)
    const doc = documentFor("recover")
    const at = (id) => doc.getElementById(id)
    await recoveryRun(doc, account.env)
    at("code-input").value = account.code
    await at("enter-code").click()
    const code = () => at("code").children.map(({textContent = ""}) => textContent).join("")
    return {...account, accountCode: account.code, net, doc, at, code, entries: () => net.logs.get(account.identifier).length}
  }

  test("everything is replaced only once its person said yes to what that ends, and nothing before the new code is saved", async () => {
    const page = await opened()
    const before = page.entries()
    const stands = () => ["replace", "replacing", "show-code"].map((id) => !page.at(id).hidden)
    assert.deepEqual(stands(), [true, false, false])
    await page.at("replace").click()
    assert.deepEqual([stands(), page.code(), page.doc.activeElement], [[false, true, false], "", page.at("replacing-text")], "asked, with the keyboard on what is only read")
    page.at("replace-no").click()
    assert.deepEqual([stands(), page.doc.activeElement], [[true, false, false], page.at("replace")])
    await page.at("replace").click()
    await page.at("replace-yes").click()
    assert.deepEqual([stands()[2], page.entries()], [true, before], "nothing is ended yet")
    page.at("saved").click()
    await until(() => page.entries() > before && !page.at("saved")["aria-disabled"])
    assert.deepEqual([stands(), page.at("no-keys").hidden], [[true, false, false], false])
    assert.equal(page.at("added-note").textContent, "Everything is replaced. Your old recovery code opens nothing any more: throw it away. Now add a passkey.")
    await presses(page.at, "add-passkey")
    await until(() => page.at("added-note").textContent.startsWith("Your passkey is added."))
    assert.equal(page.at("added-note").textContent, "Your passkey is added. Now sign in again on each computer, and confirm with it once for each CYFR. If a computer is gone for good and you have not removed it in your CYFR, do that as soon as you are in.")
    const [, above, asks] = readFileSync(new URL("../src/recover.html", import.meta.url), "utf8").match(/([\s\S]*)<div id="replacing-text">([\s\S]*?)<\/div>/)
    assert.match(above, /If you still have a computer, don't remove it first: an administrator may have to let it in again\.<\/p>\n<div class="actions"><button[^>]* id="replace">/, "said before the first press")
    for (const ends of ["passkey", "device", "recovery code", "publishing key", "CYFR app", "usually within five minutes"]) assert.ok(asks.includes(ends), ends)
    for (const then of ["Then add a passkey and sign in again. Each CYFR asks for your new passkey once on each computer you haven't removed.</p>", "<p><strong>If a computer is gone for good, remove it in your CYFR too:</strong> then it stays out.</p>"]) assert.ok(asks.includes(then), then)
  })

  test("whoever replaced everything here signs in to the app with the new passkey at the first press, and one that is kept stays the one asked for", async () => {
    const own = identity.keys.passkey_1
    const made = identity.keys.passkey_2
    const app = async (page) => {
      const doc = documentFor("device")
      const went = []
      await deviceRun(doc, {...page.env, location: {hash: `#${asks(identity.keys.device_1)}`}, navigate: (url) => went.push(url)})
      const who = doc.getElementById("who").hidden
      await doc.getElementById("use-passkey").click()
      return [who, doc.getElementById("ask-error").textContent, went.length]
    }
    const page = await opened()
    const memory = remembered(page.env.storage)
    const first = {identifier: page.identifier, key: {credential_id: own.credential_id}}
    memory.keep(first)
    await presses(page.at, "replace")
    page.at("saved").click()
    await until(() => page.at("added-note").textContent.startsWith("Everything is replaced."))
    assert.equal(memory.account(), null, "the old one opens nothing")
    page.env.passkeys = await authenticator(made, page.identifier)
    await presses(page.at, "add-passkey")
    await until(() => page.at("added-note").textContent.startsWith("Your passkey is added."))
    assert.equal(memory.account().key.credential_id, made.credential_id)
    assert.deepEqual(await app(page), [false, "", 1])
    assert.deepEqual(page.env.passkeys.calls.filter(({assert}) => assert).map(({assert: {allow}}) => allow?.map(b64)), [[made.credential_id]], "once, and that one")

    // A second passkey beside one that works changes nothing of whose turn it is.
    const beside = await opened()
    const held = remembered(beside.env.storage)
    held.keep({identifier: beside.identifier, key: {credential_id: own.credential_id}})
    beside.env.passkeys = await authenticator(made, beside.identifier)
    await presses(beside.at, "add-passkey")
    await until(() => beside.at("added-note").textContent.startsWith("Your passkey is added."))
    assert.equal(held.account().key.credential_id, own.credential_id)
  })

  test("whoever changes their account with its code takes nobody else's place here, by itself and on the way to a CYFR, and does on the way to the app", async () => {
    const bob = {identifier: `per_${"b".repeat(64)}`, key: {credential_id: identity.keys.passkey_1.credential_id}}
    const page = await opened()
    remembered(page.env.storage).keep(bob)
    const again = documentFor("recover")
    const at = (id) => again.getElementById(id)
    await recoveryRun(again, {...page.env, passkeys: await authenticator(identity.keys.passkey_2, page.identifier)})
    at("code-input").value = page.accountCode
    await at("enter-code").click()
    await presses(at, "replace")
    at("saved").click()
    await until(() => at("added-note").textContent.startsWith("Everything is replaced."))
    await presses(at, "add-passkey")
    await until(() => at("added-note").textContent.startsWith("Your passkey is added."))
    assert.deepEqual(remembered(page.env.storage).account(), bob)

    for (const [what, more, stays] of [["a CYFR", {}, true], ["the app", {hash: `#device=${asks(identity.keys.device_1)}`, request: {expires_at: 1790000600000}}, false]]) {
      const storage = memoryStorage()
      remembered(storage).keep(bob)
      const way = await recovering("sign_in", {...more, wrap: (env) => ({...env, storage})})
      assert.deepEqual(remembered(storage).account(), stays ? bob : null, `${what}, once the code is typed`)
      await way.press("make-passkey")
      assert.deepEqual(remembered(storage).account(), stays ? bob : {identifier: way.identifier, key: {credential_id: identity.keys.passkey_2.credential_id}}, `${what}, once there is a passkey`)
    }
  })

  test("a passkey that was added here and is gone again elsewhere is not remembered anew", async () => {
    const page = await opened()
    const memory = remembered(page.env.storage)
    page.env.passkeys = await authenticator(identity.keys.passkey_2, page.identifier)
    await presses(page.at, "add-passkey")
    await until(() => page.at("added-note").textContent.startsWith("Your passkey is added."))
    assert.equal(memory.account().key.credential_id, identity.keys.passkey_2.credential_id)
    await (await Recovery.open(page.env, await here(page.env), page.accountCode)).removeKey(identity.keys.passkey_2.kid)
    await presses(page.at, "add-code")
    page.at("saved").click()
    assert.equal(memory.account(), null, "nor while the change is on its way")
    await until(() => !page.at("saved")["aria-disabled"])
    assert.equal(memory.account(), null)
  })

  test("on the way to the app the one passkey that is left is expected, where the one remembered was replaced elsewhere", async () => {
    const page = await opened()
    const memory = remembered(page.env.storage)
    memory.keep({identifier: page.identifier, key: identity.keys.passkey_1})
    const elsewhere = await Recovery.open({...page.env, passkeys: await authenticator(identity.keys.passkey_2, page.identifier)}, await here(page.env), page.accountCode)
    await elsewhere.addPasskey()
    await elsewhere.removeKey(identity.keys.passkey_1.kid)
    const doc = documentFor("recover")
    await recoveryRun(doc, {...page.env, location: {hash: `#device=${asks(identity.keys.device_2)}`}})
    doc.getElementById("code-input").value = page.accountCode
    await doc.getElementById("enter-code").click()
    assert.equal(page.env.storage.length, 0)
    doc.getElementById("have-link").click()
    assert.deepEqual([memory.account(), memory.account()], [{identifier: page.identifier, key: {credential_id: identity.keys.passkey_2.credential_id}}, null])
  })

  test("what is remembered of an account follows its keys: nobody else's goes, and one that is only expected is still expected", () => {
    const storage = memoryStorage()
    const memory = remembered(storage)
    const [alice, bob] = ["a", "b"].map((digit) => `per_${digit.repeat(64)}`)
    const [one, two] = [identity.keys.passkey_1, identity.keys.passkey_2].map(({credential_id}) => ({credential_id}))
    memory.keep({identifier: bob, key: one})
    memory.follows(alice, [], null)
    memory.follows(alice, [two], two)
    assert.deepEqual(memory.account(), {identifier: bob, key: one})
    memory.expects({identifier: bob, key: two})
    assert.deepEqual(memory.account(), {identifier: bob, key: one}, "one that was used here is asked for before one that is expected")
    memory.forget({identifier: alice, key: one})
    memory.forget({identifier: bob, key: two})
    assert.deepEqual(memory.account(), {identifier: bob, key: one})
    memory.forget({identifier: bob, key: one})
    assert.equal(memory.account(), null)
    memory.expects({identifier: bob, key: one})
    memory.follows(bob, [one, two], two)
    assert.deepEqual([memory.account(), memory.account()], [{identifier: bob, key: one}, null], "it is answered once")
    memory.follows(bob, [one, two], null)
    assert.equal(memory.account(), null, "nobody is remembered who did not use one here")
  })

  test("loaded again after everything was replaced, the page says what is left by the account's log, until there is a passkey", async () => {
    const page = await opened()
    await presses(page.at, "replace")
    const code = page.code()
    page.at("saved").click()
    await until(() => page.at("added-note").textContent.startsWith("Everything is replaced."))
    const again = async () => {
      const doc = documentFor("recover")
      await recoveryRun(doc, page.env)
      doc.getElementById("code-input").value = code
      await doc.getElementById("enter-code").click()
      return (id) => doc.getElementById(id)
    }
    const at = await again()
    assert.equal(at("added-note").textContent, page.at("added-note").textContent)
    await at("add-passkey").click()
    assert.match(at("added-note").textContent, /^Your passkey is added\. Now sign in again on each computer/)
    assert.equal((await again())("added-note").hidden, true)
  })

  test("Copied is said of a code only while that one is on the clipboard, however late the writing of another ends", async () => {
    const own = Object.getOwnPropertyDescriptor(globalThis, "navigator")
    const writes = []
    Object.defineProperty(globalThis, "navigator", {configurable: true, value: {clipboard: {writeText: (text) => new Promise((ends, refuses) => writes.push({text, ends, refuses}))}}})
    try {
      const page = await opened()
      const copy = page.at("copy")
      const lands = async (nth, how = "ends") => {
        writes[nth][how]()
        await settled()
        return copy.textContent
      }
      await presses(page.at, "add-code")
      void copy.onclick()
      page.at("saved").click()
      await until(() => !page.at("account").hidden && !page.at("saved")["aria-disabled"])
      await presses(page.at, "replace")
      // The first is written while the second is on the page, and once more after that one was.
      assert.equal(await lands(0), "Copy")
      void copy.onclick()
      assert.deepEqual([writes[1].text, await lands(1)], [page.code(), "Copied"])
      const first = copy.onclick
      await presses(page.at, "replace")
      void first()
      void copy.onclick()
      assert.equal(await lands(3), "Copied")
      assert.equal(await lands(2), "Copy", "the one before is on the clipboard by now")
      void copy.onclick()
      assert.equal(await lands(4, "refuses"), "Copy")
    } finally {
      Object.defineProperty(globalThis, "navigator", own)
    }
  })

  test("on the way to an app that has an account, another one's code opens nothing, and the app's own goes on", async () => {
    const net = world()
    const [alice, bob] = [await accountWithPasskey(net), await accountWithPasskey(net, "bob")]
    const passkeys = await holdingAndMaking(alice.identifier)
    for (const [account, name] of [[alice.identifier, "@alice"], [undefined, null]]) {
      const doc = documentFor("recover")
      const went = []
      const at = (id) => doc.getElementById(id)
      await recoveryRun(doc, {...alice.env, passkeys, location: {hash: `#device=${asks(identity.keys.device_1, account && {account})}`}, navigate: (to) => went.push(to)})
      const opens = async (code) => {
        at("code-input").value = code
        await at("enter-code").click()
        return [doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id), at("enter-error").textContent]
      }
      const logs = () => [alice, bob].map(({identifier}) => net.logs.get(identifier).length)
      const before = logs()
      const [shown, says] = await opens(bob.code)
      if (!name) {
        assert.deepEqual([shown, says], [["make"], ""], "an app of no account takes any")
        continue
      }
      assert.deepEqual(shown, ["enter"])
      assert.equal(says, "That recovery code is for another account than the CYFR app’s. Type the code of @alice, or choose “Use another account” in the app.")
      assert.deepEqual([logs(), passkeys.calls, went], [before, [], []])
      assert.deepEqual(await opens(alice.code), [["make"], ""])
      await at("make-passkey").click()
      assert.deepEqual([logs().map((length, nth) => length - before[nth]), went.length], [[1, 0], 1])
    }
  })

  test("a passkey added for an app whose sign-in ran out of time is said to be added, with the way back to begin again", async (t) => {
    t.mock.timers.enable({apis: ["setTimeout"]})
    for (const when of ["before the code", "before the passkey", "while it is made"]) {
      const net = world()
      const account = await accountWithPasskey(net)
      const passkeys = await holdingAndMaking(account.identifier)
      const {create} = passkeys
      const doc = documentFor("recover")
      const at = (id) => doc.getElementById(id)
      const shown = () => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
      const went = []
      const over = () => {
        account.env.clock.now += DAY
        t.mock.timers.tick(DAY)
        assert.deepEqual([at("over-note").textContent, at("start-again").hidden, at("start-again").href.split("?")[0]], ["The sign-in in the CYFR app timed out. You can still add a passkey here, then start again in the app.", false, `${nativeSignIn.scheme}:/account/none`])
        assert.deepEqual([at("make-for").hidden, at("have-way").hidden], [true, true], "nothing leads to the sign-in that is over")
        assert.equal(at("start-again").className, "button", "the page's own button is the one that adds a passkey")
      }
      passkeys.create = (options) => (when === "while it is made" && over(), create.call(passkeys, options))
      await recoveryRun(doc, {...account.env, passkeys, location: {hash: `#device=${asks(identity.keys.device_1)}`}, navigate: (to) => went.push(to)})
      if (when === "before the code") over()
      at("code-input").value = account.code
      await at("enter-code").click()
      if (when === "before the passkey") over()
      assert.deepEqual(shown(), ["make"])
      await at("make-passkey").click()
      assert.deepEqual([shown(), went, at("over-note").hidden, at("start-again").hidden, at("start-again").textContent], [["added-late"], [], true, false, "Return to the CYFR app"], when)
      assert.equal(doc.activeElement, at("added-late").heading)
      assert.equal(at("start-again").className, "button primary")
      assert.ok((await walk(net.logs.get(account.identifier))).state.keys.some(({kid}) => kid === identity.keys.passkey_2.kid))
      assert.ok(remembered(account.env.storage).account(), "and is asked for by itself the next time")
    }
  })

  test("whoever has a passkey already gets back to where it is asked for, with the request that waits", async () => {
    const account = await accountWithPasskey(world())
    const app = asks(identity.keys.device_1)
    const signs = signIn.fragments.requests.sign_in
    for (const [hash, back, now] of [[`#device=${app}`, `device#${app}`, 1790000000000], [`#request=${signs}`, `sign#${signs}`, signIn.requests.sign_in.request.expires_at - 1]]) {
      const doc = documentFor("recover")
      const at = (id) => doc.getElementById(id)
      account.env.clock.now = now
      await recoveryRun(doc, {...account.env, passkeys: await holdingAndMaking(account.identifier, {holding: true}), location: {hash}})
      at("code-input").value = account.code
      await at("enter-code").click()
      await at("make-passkey").click()
      assert.match(at("make-error").textContent, /^This account has a passkey there already\./)
      assert.deepEqual([at("make").hidden, at("have-way").hidden, at("have-link").href], [false, false, back])
    }
  })

  test("the way back asks for the passkey of whoever's code was typed, and never for that of who was here before", async () => {
    const net = world({policy: null})
    const alice = await accountWithPasskey(net)
    const bob = await accountWithPasskey(net, "bob")
    const own = [identity.keys.passkey_1.credential_id]
    for (const [who, kept, name, several] of [[alice, alice, "alice"], [bob, alice, "bob"], [bob, null, "bob"], [bob, alice, null, true]]) {
      if (several) await (await Recovery.open({...bob.env, passkeys: await holdingAndMaking(bob.identifier)}, await here(bob.env), bob.code)).addPasskey()
      const storage = memoryStorage()
      if (kept) remembered(storage).keep({identifier: kept.identifier, key: identity.keys.passkey_1})
      const env = {...who.env, storage}
      const doc = documentFor("recover")
      await recoveryRun(doc, {...env, location: {hash: `#device=${asks(identity.keys.device_1)}`}})
      doc.getElementById("code-input").value = who.code
      await doc.getElementById("enter-code").click()
      assert.equal(remembered(storage).account()?.identifier, kept === who ? who.identifier : undefined, "nobody else is remembered from the code on, pressed or not")
      doc.getElementById("have-link").click()
      const back = documentFor("device")
      const at = (id) => back.getElementById(id)
      const went = []
      const before = who.passkey.calls.length
      await deviceRun(back, {...env, location: {hash: doc.getElementById("have-link").href.replace("device", "")}, navigate: (to) => went.push(to)})
      assert.deepEqual([at("who").hidden, at("who").hidden ? null : at("who-name").textContent.split(" ")[0]], [name === null, name && `@${name}`])
      await at("use-passkey").click()
      assert.deepEqual(who.passkey.calls.slice(before).map(({assert: {allow}}) => allow?.map(b64)), name ? [own] : [undefined, own])
      assert.equal(parseFragment(went[0].split("signed=")[1]).account, who.identifier)
    }
  })

  // Bob's recovery code typed for an app, *Use it instead* pressed, and the pages that ask for a passkey after it, by `passkeys`.
  const typedBob = async (meanwhile = () => {}) => {
    const net = world({policy: null})
    const alice = await accountWithPasskey(net)
    const bob = await accountWithPasskey(net, "bob")
    const storage = memoryStorage()
    const env = {...bob.env, storage}
    const hash = `#device=${asks(identity.keys.device_1)}`
    const doc = documentFor("recover")
    await recoveryRun(doc, {...env, location: {hash}})
    doc.getElementById("code-input").value = bob.code
    await doc.getElementById("enter-code").click()
    meanwhile(storage, alice)
    doc.getElementById("have-link").click()
    const asking = async (passkeys) => {
      const page = documentFor("device")
      await deviceRun(page, {...env, passkeys, location: {hash: hash.replace("device=", "")}})
      const whose = page.getElementById("who").hidden ? null : page.getElementById("who-name").textContent.split(" ")[0]
      return {whose, press: () => page.getElementById("use-passkey").click()}
    }
    return {bob, storage, asking}
  }

  test("the code that was typed wins over whoever another tab signed in to meanwhile", async () => {
    const {bob, asking} = await typedBob((storage, {identifier}) => remembered(storage).keep({identifier, key: identity.keys.passkey_1}))
    assert.equal((await asking(bob.passkey)).whose, "@bob")
  })

  test("an account is remembered only once its passkey was used here: where that is elsewhere, the next page names nobody", async () => {
    const {bob, storage, asking} = await typedBob()
    const first = await asking({assert: async () => Promise.reject(Object.assign(new Error("no"), {name: "NotAllowedError"}))})
    await first.press()
    assert.deepEqual([first.whose, remembered(storage).account(), (await asking(bob.passkey)).whose], ["@bob", null, null])
    const used = await typedBob()
    await (await used.asking(used.bob.passkey)).press()
    assert.deepEqual([(await used.asking(used.bob.passkey)).whose, (await used.asking(used.bob.passkey)).whose], ["@bob", "@bob"])
  })

  test("the keyboard goes to what is said of the time where the link that had it goes with that, and stays anywhere else", async (t) => {
    t.mock.timers.enable({apis: ["setTimeout"]})
    for (const [on, then] of [["have-link", "over-note"], ["make-passkey", "make-passkey"]]) {
      const account = await accountWithPasskey(world())
      const doc = documentFor("recover")
      const at = (id) => doc.getElementById(id)
      await recoveryRun(doc, {...account.env, location: {hash: `#device=${asks(identity.keys.device_1)}`}})
      at("code-input").value = account.code
      await at("enter-code").click()
      at(on).focus()
      account.env.clock.now += DAY
      t.mock.timers.tick(DAY)
      assert.equal(doc.activeElement, at(then), on)
    }
  })

  test("a passkey that is added with the code replaces none that the account lists, and where there is one already it is said to be there", async () => {
    const net = world()
    const account = await accountWithPasskey(net)
    const passkeys = await holdingAndMaking(account.identifier, {holding: true})
    const before = net.logs.get(account.identifier).length
    for (const [hash, button, error] of [["", "add-passkey", "account-error"], [`#device=${asks(identity.keys.device_1)}`, "make-passkey", "make-error"]]) {
      const doc = documentFor("recover")
      const at = (id) => doc.getElementById(id)
      await recoveryRun(doc, {...account.env, passkeys, location: {hash}})
      at("code-input").value = account.code
      await at("enter-code").click()
      await at(button).click()
      assert.deepEqual(passkeys.calls.at(-1).create.exclude.map(b64), [identity.keys.passkey_1.credential_id])
      assert.equal(at(error).textContent, "This account has a passkey there already. Try to use that one, or choose another device or a security key.")
      assert.equal(net.logs.get(account.identifier).length, before)
    }
    // Once the account lists it no more it is nobody's, and is replaced.
    const recovery = await Recovery.open({...account.env, passkeys}, await here(account.env), account.code)
    await recovery.removeKey(identity.keys.passkey_1.kid)
    await recovery.addPasskey()
    assert.deepEqual([passkeys.calls.at(-1).create.exclude, recovery.state.keys.map(({kid}) => kid)], [[], [identity.keys.passkey_2.kid]])
  })

  test("a new code begins as every code of the account does, and its page says how to tell it from the old one, and what becomes of that", async () => {
    for (const [id, old] of [["add-code", "Your old code keeps working."], ["replace", "Keep your old code until this page says that everything is replaced."]]) {
      const page = await opened()
      await presses(page.at, id)
      const [was, is] = [page.accountCode, page.code()].map((code) => code.split("-"))
      assert.deepEqual(was.slice(0, 7), is.slice(0, 7), "CYFR and six groups name the account")
      assert.notEqual(was.at(-1), is.at(-1))
      assert.equal(page.at("old-code").textContent, `${old} Both begin alike, since that part names your account. Tell them apart by how they end.`)
    }
  })

  test("an account with as many recovery codes as it can have is offered no more, and one that was shown before that is not to be made again", async () => {
    const FULL = "Your account has 8 recovery codes, the most it can have. To start again with one, press Replace everything."
    const page = await opened()
    const elsewhere = await Recovery.open(page.env, await here(page.env), page.accountCode)
    const makes = async (count) => {
      for (let made = 0; made < count; made++) await elsewhere.addCode((await elsewhere.drawCode()).key)
    }
    await makes(6)
    await page.at("add-code").click()
    assert.deepEqual([page.at("show-code").hidden, page.at("account-error").textContent], [false, ""], "the eighth")
    await makes(1)
    const before = page.entries()
    await page.at("saved").click()
    await until(() => !page.at("account-error").hidden && !page.at("saved")["aria-disabled"])
    assert.deepEqual([page.at("account-error").textContent, page.at("code-note").textContent, page.at("retry").hidden], [FULL, "Your new recovery code does not work.", true])
    await page.at("add-code").click()
    assert.deepEqual([page.at("show-code").hidden, page.code(), page.at("account-error").textContent, page.entries()], [true, "", FULL, before])
    await presses(page.at, "replace")
    await page.at("saved").click()
    await until(() => page.entries() === before + 1 && !page.at("added-note").hidden)
    await page.at("add-code").click()
    assert.equal(page.at("show-code").hidden, false, "there is room again")
  })

  test("whoever removes a passkey or a device is told that a recovery code lost with it still opens the account, and where that ends", async () => {
    const page = await opened()
    assert.equal(page.at("removed-note").hidden, true)
    const removes = async (at) => {
      const row = at("keys").children.at(-1)
      row.children[1].click()
      await row.children[2].click()
    }
    const lost = "Removed. Was your recovery code with it, on paper or in a file? Then whoever has it can still open your account"
    await removes(page.at)
    assert.equal(page.at("removed-note").textContent, `${lost}: press Replace everything.`)
    const doc = documentFor("devices")
    const at = (id) => doc.getElementById(id)
    await withDevice(page.env)
    await devicesRun(doc, {...page.env, location: {hash: ""}})
    await at("open").click()
    assert.deepEqual([at("removed-note").hidden, at("removed-way").hidden], [true, true])
    await removes(at)
    assert.equal(at("removed-note").textContent, `${lost}. If you have it too, use it and press Replace everything.`)
    assert.equal(at("removed-way").hidden, false)
    assert.match(readFileSync(new URL("../src/devices.html", import.meta.url), "utf8"), /<p id="removed-way" hidden><a href="recover">Use your recovery code<\/a><\/p>/)
  })
})

describe("one press at a time", () => {
  test("the code a person saved is the one its change puts on the account, whatever is pressed while it is made", async () => {
    for (const first of ["add-code", "replace"]) {
      const net = world()
      const {env, code, identifier} = await accountWithPasskey(net)
      const doc = documentFor("recover")
      const at = (id) => doc.getElementById(id)
      const drawnCode = () => at("code").children.map(({textContent = ""}) => textContent).join("")
      await recoveryRun(doc, env)
      at("code-input").value = code
      await at("enter-code").click()
      await presses(at, first)
      const saved = drawnCode()
      const go = heldReads(env)
      at("saved").click()
      assert.equal(at("account").hidden, false, first)
      for (const other of ["add-code", "replace", "add-passkey"]) await at(other).click()
      at("keys").children[0].children[1].click()
      assert.deepEqual([at("show-code").hidden, at("keys").children[0].children.length], [true, 2], `${first}: nothing else begins`)
      go()
      await until(() => !at("saved")["aria-disabled"])
      const place = await here(env)
      assert.equal((await Recovery.open(env, place, saved)).identifier, identifier, `${first}: the code saved recovers`)
      assert.equal(net.logs.get(identifier).length, 3, first)
      // The page is whole again once the change is made.
      await at("add-code").click()
      assert.equal(at("show-code").hidden, false, first)
    }
  })

  test("a passkey that fails leaves the keyboard on its button, and a second press while it is asked for asks nothing", async () => {
    for (const [page, run, id, errorId] of [["sign", run_sign, "use-passkey", "ask-error"], ["devices", devicesRun, "open", "ask-error"], ["device", deviceRun, "use-passkey", "ask-error"]]) {
      let asked = 0
      let refuse
      const assert_ = () => (asked++, new Promise((_resolve, reject) => (refuse = () => reject(Object.assign(new Error("no"), {name: "NotAllowedError"})))))
      const doc = documentFor(page)
      const hash = page === "device" ? `#${asks(identity.keys.device_1)}` : `#${signIn.fragments.requests.sign_in}`
      const {request} = signIn.requests.sign_in
      await run(doc, {...environment({assert: assert_}, world(), {now: request.expires_at - 1}), location: {hash}})
      const button = doc.getElementById(id)
      button.focus()
      const pressed = button.click()
      await until(() => asked > 0)
      await button.click()
      assert.deepEqual([asked, button["aria-disabled"], doc.activeElement === button], [1, "true", true], page)
      refuse()
      await pressed
      assert.equal(doc.getElementById(errorId).textContent, page === "devices" ? NONE_PICKED : NONE_YET, page)
      assert.deepEqual([button["aria-disabled"], doc.activeElement === button], [undefined, true], page)
    }
  })

  /** Each page that asks a passkey for somebody who waits for a while alone: opened a moment before that is over, with `answers` for the passkey. */
  const waitedFor = async (answers) => {
    const net = world()
    const account = await accountWithPasskey(net)
    const letIn = signIn.requests.let_in.request
    const signs = signIn.requests.sign_in.request
    const until = {device: 1790000600000, let_in: letIn.expires_at, sign: signs.expires_at}
    const pages = {
      device: ["device", deviceRun, `#${asks(identity.keys.device_1)}`, account.passkey],
      let_in: ["sign", run_sign, `#${fragment(letIn)}`, cannedPasskey(signIn.answers.passkey_let_in, () => {})],
      sign: ["sign", run_sign, `#${signIn.fragments.requests.sign_in}`, cannedPasskey(signIn.answers.passkey_sign_in, () => {})]
    }
    const opened = {}
    for (const [name, [page, run, hash, passkey]] of Object.entries(pages)) {
      const doc = documentFor(page)
      const went = []
      const env = {...environment(null, net, {now: until[name] - 1}), location: {hash}, navigate: (to) => went.push(to.split("?")[0].split("#")[0])}
      env.passkeys = {assert: (options) => answers(passkey, options, () => (env.clock.now = until[name]))}
      await run(doc, env)
      opened[name] = {doc, env, went, over: () => (env.clock.now = until[name]), at: (id) => doc.getElementById(id), shown: () => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)}
    }
    return opened
  }
  const [DONE, LET_IN, NONE] = ["done", "let-in", "none"].map((path) => `${nativeSignIn.scheme}:/account/${path}`)

  test("what was signed for the app is handed over for as long as the app takes it, and whoever comes back later reads what holds whether it did", async () => {
    const pages = await waitedFor((passkey, options) => passkey.assert(options))
    for (const [name, link] of [["device", DONE], ["let_in", LET_IN]]) {
      for (const comes of ["by the button", "to the page"]) {
        const {doc, at, went, over, shown} = comes === "by the button" ? pages[name] : (await waitedFor((passkey, options) => passkey.assert(options)))[name]
        await at("use-passkey").click()
        assert.deepEqual([shown(), went], [["signed"], [link]], name)
        at("return").click()
        doc.heard.visibilitychange()
        assert.deepEqual([shown(), went, at("opens").hidden], [["signed"], [link, link], false], "nothing of it is over")
        over()
        if (comes === "to the page") doc.heard.visibilitychange()
        else at("return").click()
        assert.deepEqual([shown(), at("opens").hidden, went.slice(2)], [["handed"], true, comes === "to the page" ? [] : [NONE]], `${name}, ${comes}`)
      }
    }
  })

  // Only the app knows whether it took what it was handed.
  test("whoever only looks at the page is told that the time is over as soon as it is, before anything is signed and while it is, and after that what holds either way", async (t) => {
    const words = (page, section) => readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8").match(new RegExp(`<section id="${section}" hidden>\\n<h1>(.*)</h1>\\n<p>(.*)</p>`)).slice(1)
    assert.deepEqual(words("device", "handed"), ["You can close this page", "If the CYFR app is not signed in, start again there."])
    assert.deepEqual(words("sign", "handed"), ["You can close this page", "If this computer was not let in, press <strong>Confirm with your passkey</strong> in the CYFR app again."])
    t.mock.timers.enable({apis: ["setTimeout"]})
    for (const name of ["device", "let_in"]) {
      for (const when of ["before", "while", "after"]) {
        let settle
        const prompt = new Promise((done) => (settle = done))
        const {doc, env, at, went, over, shown} = (await waitedFor((passkey, options) => (when === "while" ? prompt.then(() => passkey.assert(options)) : passkey.assert(options))))[name]
        const leads = []
        at("return").addEventListener = () => leads.push("another")
        const pressed = when === "before" ? null : at("use-passkey").click()
        if (when === "after") await pressed
        const end = when === "after" ? "handed" : "over"
        over()
        assert.deepEqual(shown(), [when === "after" ? "signed" : "ask"])
        t.mock.timers.tick(1)
        assert.deepEqual([shown(), doc.title, doc.activeElement, at("return").hidden, at("return").disabled, at("opens").hidden], [[end], at(end).heading.textContent, at(end).heading, false, false, true], `${name}, ${when}`)
        const handed = went.length
        at("return").click()
        assert.deepEqual(went.slice(handed), [NONE])
        // A press on what is gone, a prompt that ends late and a clock set back change nothing.
        await at("use-passkey").click()
        settle()
        await pressed
        env.clock.now -= 60_000
        doc.heard.visibilitychange()
        assert.deepEqual([shown(), went.slice(handed), leads], [[end], [NONE], []], `${name}, ${when}`)
      }
    }
  })

  test("whoever puts the passkey away once the time is over is told that it is, and not to try again", async () => {
    const pages = await waitedFor(async (_passkey, _options, over) => {
      over()
      throw Object.assign(new Error("no"), {name: "NotAllowedError"})
    })
    for (const name of ["device", "let_in"]) {
      const {at, shown, went} = pages[name]
      await at("use-passkey").click()
      assert.deepEqual([shown(), went], [["over"], []], name)
    }
    const {at, shown} = pages.sign
    await at("use-passkey").click()
    assert.deepEqual([shown(), at("refused-text").textContent, at("ask-error").textContent, at("start-again").textContent], [["refused"], "This request has expired.", "", "Start again at https://alice.example"])
  })

  test("a name and its terms stay as they were asked with until the answer, and can be changed after a refusal", async () => {
    const net = world()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const {create} = passkey
    let answers
    passkey.create = (options) => new Promise((made, refuse) => (answers = {made: () => made(create(options)), refuse: () => refuse(Object.assign(new Error("no"), {name: "NotAllowedError"}))}))
    const doc = documentFor("new")
    const at = (id) => doc.getElementById(id)
    await createdRun(doc, environment(passkey, net))
    at("name").value = "alice"
    at("accept").checked = true
    at("name").handlers.input()
    const held = () => ["name", "accept"].map((id) => at(id).disabled)
    for (const end of ["refuse", "made"]) {
      answers = null
      const pressed = at("create").click()
      await until(() => answers)
      assert.deepEqual(held(), [true, true])
      answers[end]()
      await pressed
      assert.deepEqual([held(), at("show-code").hidden], [[false, false], end === "refuse"])
    }
  })

  test("each section that takes another's place has the keyboard at its heading, and names the tab", async () => {
    const net = world({policy: null})
    const doc = documentFor("new")
    const at = (id) => doc.getElementById(id)
    const hears = () => [doc.title, doc.activeElement?.textContent]
    await createdRun(doc, environment(await authenticator(identity.keys.passkey_1, null), net))
    assert.deepEqual(hears(), ["Get your @name", undefined], "the page's first section leaves both")
    at("name").value = "alice"
    at("name").handlers.input()
    at("create").focus()
    await at("create").click()
    assert.deepEqual(hears(), ["Save your recovery code", "Save your recovery code"])
    net.handles.set("alice", `per_${"0".repeat(64)}`)
    await at("saved").click()
    assert.deepEqual(hears(), ["Choose another name", "Choose another name"])
    at("rename-name").value = "alice2"
    await at("rename-submit").click()
    assert.deepEqual(hears(), ["Your @name is ready", "Your @name is ready"])
  })

  test("the keyboard stays in the list of keys: at the question, at the button that asked, and at what takes a key's place", async () => {
    const net = world({policy: null})
    const account = await accountWithPasskey(net)
    await withDevice(account.env)
    const passkeys = await holdingAndMaking(account.identifier)
    const doc = documentFor("devices")
    const at = (id) => doc.getElementById(id)
    await devicesRun(doc, {...account.env, passkeys})
    await at("open").click()
    at("add-passkey").focus()
    await at("add-passkey").click()
    assert.equal(doc.activeElement, at("add-passkey"), "a list drawn anew takes the keyboard from nothing else")
    const rows = () => at("keys").children
    const [, device, added] = rows()
    for (const [row, next] of [[device, added.children[0].textContent], [added, rows()[0].children[0].textContent]]) {
      const kid = row["data-kid"]
      const shown = rows().find((row) => row["data-kid"] === kid)
      const [text, ask] = shown.children
      assert.deepEqual([ask.textContent, ask["aria-label"]], ["Remove", `Remove ${text.textContent}`])
      ask.focus()
      ask.click()
      const [, question, , keep] = shown.children
      assert.deepEqual([doc.activeElement === question, keep["aria-label"]], [true, `Keep ${text.textContent}`])
      keep.focus()
      keep.click()
      assert.equal(doc.activeElement, ask)
      ask.click()
      const yes = shown.children[2]
      assert.equal(yes["aria-label"], `Remove ${text.textContent}`)
      yes.focus()
      await yes.click()
      assert.deepEqual([rows().some((row) => row["data-kid"] === kid), doc.activeElement.children[0].textContent], [false, next])
    }
  })

  test("where the last key is ended, the keyboard goes to the words that there is none", async () => {
    const account = await accountWithPasskey(world({policy: null}))
    const doc = documentFor("publishing")
    const at = (id) => doc.getElementById(id)
    await publishingRun(doc, {...account.env, leaving: () => {}})
    await at("open").click()
    at("label").value = "laptop"
    await at("make-key").click()
    at("saved").click()
    const [row] = at("keys").children
    row.children[1].click()
    row.children[2].focus()
    await row.children[2].click()
    assert.deepEqual([at("no-keys").hidden, doc.activeElement === at("no-keys")], [false, true])
  })

  test("where the button pressed is gone, the keyboard goes to what is said", async () => {
    const {request} = signIn.requests.sign_in
    const doc = documentFor("sign")
    const env = {...environment(null, world(), {now: request.expires_at - 1}), location: {hash: `#${signIn.fragments.requests.sign_in}`}}
    await run_sign(doc, env)
    env.clock.now = request.expires_at
    doc.getElementById("use-passkey").focus()
    await doc.getElementById("use-passkey").click()
    assert.equal(doc.activeElement.textContent, "This page cannot continue")
    assert.equal(doc.getElementById("refused-text").textContent, "This request has expired.")
  })
})

describe("/account/publishing", () => {
  // The page of an account named alice, whose passkey answers, and what its
  // browser keeps.
  async function publishing({publishers = []} = {}) {
    const net = world({policy: null})
    const account = await accountWithPasskey(net)
    net.publishers.set(account.identifier, publishers)
    const before = account.passkey.calls.length
    const prompts = () => account.passkey.calls.length - before
    const opened = async () => {
      const doc = documentFor("publishing")
      const at = (id) => doc.getElementById(id)
      const addresses = []
      const env = {...account.env, leaves: null, readdress: (address) => addresses.push(address), leaving: (does) => (env.leaves = does)}
      await publishingRun(doc, env)
      const lines = () => at("keys").children.map((row) => row.children[0].textContent)
      const make = async (label, namespace = "alice") => {
        at("label").value = label
        at("namespace").value = namespace
        await at("make-key").click()
      }
      return {doc, at, env, lines, make, addresses}
    }
    return {...account, net, prompts, opened, page: await opened()}
  }
  const refused = () => Object.assign(new Error("not allowed"), {name: "NotAllowedError"})
  const shown = (doc) => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
  const everything = (doc) => {
    const text = (node) => [node.textContent ?? "", node.value ?? "", ...(node.children ?? []).flatMap(text)]
    return doc.querySelectorAll().flatMap((section) => text(section)).join(" ") + ["key", "label", "list-error", "copy"].map((id) => text(doc.getElementById(id)).join(" ")).join(" ")
  }

  // The registry's own host is another than the one that serves these pages: it says so itself, and nothing here guesses it.
  test("beside a new key stands the registry it is for, as that says it, and no host where it says none", async () => {
    const says = async (answer) => {
      const {net, opened} = await publishing()
      net.discovery = answer
      const {at, make} = await opened()
      await at("open").click()
      await make("a key")
      return [at("key").textContent !== "", ...["for-host", "to-host", "to-address"].map((id) => at(id).textContent)]
    }
    assert.deepEqual(await says({registry: `registry.${RP_ID}`, version: "v1", push_token_format: "cyfr_pt_"}), [true, `registry.${RP_ID}`, `registry.${RP_ID}`, `https://registry.${RP_ID}`])
    for (const answer of [undefined, {}, {registry: 7}, {registry: "https://registry.example/x"}, {registry: "not a host"}]) {
      assert.deepEqual(await says(answer), [true, `the registry of ${RP_ID}`, "of that registry", "of that registry"], JSON.stringify(answer))
    }
  })

  test("a key is made for the namespace chosen, shown once, and listed by its name alone from then on", async () => {
    const {net, prompts, opened, page, env, identifier} = await publishing({publishers: ["acme-corp.example.com"]})
    const {doc, at, lines, make, addresses} = page
    await at("open").click()
    assert.deepEqual([shown(doc), prompts(), lines(), at("no-keys").hidden, at("make").hidden, at("no-name").hidden], [["list"], 2, [], false, false, true])
    assert.deepEqual(at("namespace").children.map(({value, textContent}) => [value, textContent]), [["alice", "@alice"], ["acme-corp.example.com", "acme-corp.example.com"]])
    await make("  build machine ", "acme-corp.example.com")
    const [{token, by}] = net.tokens
    assert.deepEqual([shown(doc), at("key").textContent, prompts(), by], [["made"], token, 3, identifier])
    assert.deepEqual(net.sent.at(-1).body, {label: "build machine", namespace: "acme-corp.example.com"})
    assert.equal(env.storage.length, 0, "the browser keeps nothing of it")
    assert.deepEqual(addresses, [], "nor does an address")
    at("saved").click()
    assert.deepEqual([shown(doc), at("key").textContent, at("copy").onclick], [["list"], "", null])
    assert.equal(everything(doc).includes(token), false)
    assert.equal(lines().length, 1)
    assert.match(lines()[0], /^build machine, for acme-corp\.example\.com, made .*2026.*, never used$/)

    const again = await opened()
    await again.at("open").click()
    assert.deepEqual(again.lines(), lines())
    assert.equal(everything(again.doc).includes(token), false)
  })

  test("a key on the page is gone once the page is left, also where the browser shows it again as it was", async () => {
    const {net, page} = await publishing()
    await page.at("open").click()
    await page.make("laptop")
    page.env.leaves()
    assert.deepEqual([shown(page.doc), page.at("key").textContent, everything(page.doc).includes(net.tokens[0].token)], [["list"], "", false])
    assert.match(page.lines()[0], /^laptop, for @alice, /)
  })

  test("a key that is made as the page is left is shown to nobody who comes back to it, and is listed to be ended", async () => {
    const {net, env, opened} = await publishing()
    let answers
    const held = new Promise((resolve) => (answers = resolve))
    env.fetch = async (url, init) => {
      const answer = await net.fetch(url, init)
      if (new URL(url).pathname === ROUTES["tokens.mint"]) await held
      return answer
    }
    const page = await opened()
    await page.at("open").click()
    const made = page.make("laptop")
    await until(() => net.tokens.length === 1)
    page.env.leaves()
    await settled()
    assert.deepEqual(page.lines(), [], "nothing came yet")
    answers()
    await made
    assert.deepEqual([shown(page.doc), page.at("copy").onclick, everything(page.doc).includes(net.tokens[0].token)], [["list"], null, false])
    assert.match(page.lines()[0], /^laptop, for @alice, /)
    assert.equal(page.at("list-error").textContent, "You left this page before your new key could be shown. Make another, and end this one: laptop")
    await page.make("another")
    assert.deepEqual(shown(page.doc), ["made"])
  })

  test("a key is ended after a question, and one that has ended already is gone as well", async () => {
    const {net, prompts, page} = await publishing()
    const {at, lines, make} = page
    await at("open").click()
    for (const name of ["laptop", "phone"]) {
      await make(name)
      at("saved").click()
    }
    const row = (n) => at("keys").children[n]
    const asked = prompts()
    row(0).children[1].click()
    assert.deepEqual([row(0).children[1].textContent, row(0).children[2].textContent, prompts()], ["End phone? Nothing can be published with it any more. What is published stays.", "End", asked])
    row(0).children[3].click()
    assert.equal(net.tokens.length, 2, "Keep ends nothing")
    row(0).children[1].click()
    await row(0).children[2].click()
    assert.deepEqual([net.tokens.map(({label}) => label), lines().length, prompts()], [["laptop"], 1, asked + 1])
    net.tokens.length = 0
    row(0).children[1].click()
    await row(0).children[2].click()
    assert.deepEqual([lines(), at("list-error").textContent, at("no-keys").hidden], [[], "", false])
  })

  test("who has no name is sent to get one, and a key without a name, or with one nobody can read, is not asked for", async () => {
    const {net, page, prompts} = await publishing()
    await page.at("open").click()
    const sent = net.sent.length
    for (const [name, says] of [["  ", "Give the key a name."], ["Café", "Use plain letters, digits and signs for the name, 64 at most."]]) {
      await page.make(name)
      assert.deepEqual([page.at("list-error").textContent, net.sent.length, prompts()], [says, sent, 2])
    }
    net.handles.clear()
    await page.make("laptop")
    assert.equal(page.at("list-error").textContent, "You may not publish under that name any more.")
    const nameless = await publishing()
    nameless.net.handles.clear()
    await nameless.page.at("open").click()
    assert.deepEqual([nameless.page.at("make").hidden, nameless.page.at("no-name").hidden], [true, false])
  })

  const PERHAPS_MADE = "No answer came, so the key may have been made. Look again before you make another."
  const PERHAPS_ENDED = "No answer came, so the key may have ended. Look again."

  test("a key whose answer was lost may have been made: no other is, until the list was read again, where it can be ended", async () => {
    const {net, page, prompts} = await publishing()
    const {doc, at, lines, make} = page
    const says = () => [at("list-error").textContent, at("look").hidden, at("make-key").disabled]
    await at("open").click()
    await make("phone")
    at("saved").click()
    net.lose("/v1/tokens/mint")
    await make("laptop")
    assert.deepEqual([shown(doc), says(), lines().length, doc.activeElement === at("look")], [["list"], [PERHAPS_MADE, false, true], 1, true])
    // Ending another key, or a list that does not come, does not make it known.
    at("keys").children[0].children[1].click()
    await at("keys").children[0].children[2].click()
    assert.deepEqual([lines(), says()], [[], [PERHAPS_MADE, false, true]])
    net.lose("/v1/tokens/list")
    await at("look").click()
    assert.deepEqual(says(), ["CYFR could not be reached. Check your connection and try again.", false, true])
    const asked = prompts()
    await at("look").click()
    assert.deepEqual([lines().length, says(), prompts(), at("label").value], [1, ["", true, false], asked + 1, "laptop"])
    assert.equal(everything(doc).includes(net.tokens[0].token), false)
    at("keys").children[0].children[1].click()
    net.lose("/v1/tokens/revoke")
    await at("keys").children[0].children[2].click()
    assert.deepEqual([net.tokens.length, lines().length, says()], [0, 1, [PERHAPS_ENDED, false, true]])
    await at("look").click()
    assert.deepEqual([lines(), says()], [[], ["", true, false]])
    await make("laptop")
    assert.deepEqual(shown(doc), ["made"])
  })

  test("keys of one name are told apart, in their rows and in the question that ends one", async () => {
    const {net, page} = await publishing()
    const {at, lines, make} = page
    await at("open").click()
    for (const name of ["laptop", "phone", "laptop"]) {
      await make(name)
      at("saved").click()
    }
    net.tokens[0].id = `aaaaaaaa${net.tokens[0].id.slice(8)}`
    await at("open").click()
    assert.deepEqual(lines().map((line) => line.split(", for ")[0]), ["laptop (aaaaaaaa)", "phone", "laptop (0f8fad5b)"])
    assert.equal(new Set(lines()).size, 3)
    const row = at("keys").children[2]
    row.children[1].click()
    assert.match(row.children[1].textContent, /^End laptop \(0f8fad5b\)\? /)
    await row.children[2].click()
    assert.deepEqual([net.tokens.map(({id}) => id.slice(0, 8)), lines().map((line) => line.split(", for ")[0])], [["aaaaaaaa", "0f8fad5b"], ["laptop", "phone"]])
  })

  test("looking again draws what one may publish as anew, and what was chosen stays", async () => {
    const {net, page, identifier} = await publishing({publishers: ["acme-corp.example.com"]})
    const {at, make} = page
    const offered = () => at("namespace").children.map(({value}) => value)
    await at("open").click()
    net.lose("/v1/tokens/mint")
    await make("laptop", "acme-corp.example.com")
    net.publishers.set(identifier, ["acme-corp.example.com", "example.org"])
    await at("look").click()
    assert.deepEqual([offered(), at("namespace").value], [["alice", "acme-corp.example.com", "example.org"], "acme-corp.example.com"])
  })

  test("an answer that is no key's, as something between may give, makes none on the page, and is looked for again", async () => {
    const {net, page} = await publishing()
    const {at, lines, make} = page
    await at("open").click()
    const answers = ["<html>Sign in to this network</html>", "{}", JSON.stringify({id: "x", token: "cyfr_pt_x"})]
    for (const [nth, answer] of answers.entries()) {
      net.answers = answer
      await make("laptop")
      assert.deepEqual([shown(page.doc), at("list-error").textContent, at("look").hidden, at("key").textContent, lines().length], [["list"], PERHAPS_MADE, false, "", nth], answer)
      net.answers = null
      await at("look").click()
      assert.equal(lines().length, nth + 1, "what the registry made is there")
    }
  })

  test("a passkey refused at the list is not asked twice again, and an answer that comes too late sends nothing", async () => {
    const {net, passkey, prompts, page, env} = await publishing()
    const {at} = page
    const {assert: answers} = passkey
    let refusals = 0
    passkey.assert = (options) => (options.allow && refusals++ === 0 ? Promise.reject(refused()) : answers.call(passkey, options))
    await at("open").click()
    assert.deepEqual([shown(page.doc), at("ask-error").textContent], [["ask"], "The passkey was not used. Try again."])
    const asked = prompts()
    await at("open").click()
    assert.deepEqual([shown(page.doc), prompts()], [["list"], asked + 1])
    const sent = net.sent.length
    passkey.assert = async (options) => {
      env.clock.now += 120_000
      return answers.call(passkey, options)
    }
    await page.make("laptop")
    assert.deepEqual([page.at("list-error").textContent, net.sent.length, page.at("look").hidden], ["That took too long. Try again.", sent, true])
  })

  test("a wait that ended while the computer slept, whose timer has not run, holds nothing", async (t) => {
    const {net, page} = await publishing()
    await page.at("open").click()
    t.mock.timers.enable({apis: ["Date", "setTimeout"], now: 1790000000000})
    try {
      net.refuseOnce("/v1/tokens/mint", 60)
      await page.make("laptop")
      t.mock.timers.setTime(1790000000000 + 59_000)
      await page.make("laptop")
      assert.deepEqual([page.at("list-error").textContent, page.at("make-key")["aria-disabled"]], ["Too many tries. Try again in 1 second.", "true"])
      t.mock.timers.setTime(1790000000000 + 60_000)
      await page.make("laptop")
      assert.deepEqual([shown(page.doc), page.at("make-key")["aria-disabled"]], [["made"], undefined])
    } finally {
      t.mock.timers.reset()
    }
  })

  test("as many keys as the registry makes in an hour says so, and holds the button that long", async (t) => {
    const {net, page} = await publishing()
    await page.at("open").click()
    t.mock.timers.enable({apis: ["setTimeout"]})
    try {
      net.refuseOnce("/v1/tokens/mint", 3600)
      await page.make("laptop")
      assert.deepEqual([page.at("list-error").textContent, page.at("make-key")["aria-disabled"]], ["Too many tries. Try again in 60 minutes.", "true"])
      t.mock.timers.tick(3600 * 1000)
      await page.make("laptop")
      assert.deepEqual(shown(page.doc), ["made"])
    } finally {
      t.mock.timers.reset()
    }
  })
})

describe("a server asked too often", () => {
  const STEPS = [["/directory/v1/register", 60], ["/directory/v1/per_", 7], ["/v1/handles/", 1], [ROUTES["policy.accept"], 12], [ROUTES["handle.claim"], 12]]
  const seconds = (wait) => `Too many tries. Try again in ${wait} second${wait === 1 ? "" : "s"}.`
  // `net`'s requests, each path as it is asked.
  const counted = (net) => {
    const {fetch} = net
    const asked = []
    net.fetch = (url, init) => (asked.push(new URL(url).pathname), fetch(url, init))
    return (path) => asked.filter((one) => one.startsWith(path)).length
  }
  // The new page in a browser whose passkey works, and what one with `storage` keeps.
  async function opened(net, storage = memoryStorage()) {
    const doc = documentFor("new")
    const at = (id) => doc.getElementById(id)
    const env = {...environment(await authenticator(identity.keys.passkey_1, null), net, {storage}), now: () => Date.now(), location: {hash: ""}}
    await createdRun(doc, env)
    return {doc, at, storage}
  }
  async function naming(net, storage) {
    const page = await opened(net, storage)
    page.at("name").value = "alice"
    page.at("accept").checked = true
    page.at("name").handlers.input()
    return page
  }
  const codeOn = (at) => at("code").children.map(({textContent = ""}) => textContent).join("")
  const waiting = async (t, does) => {
    t.mock.timers.enable({apis: ["setTimeout", "Date"], now: 1790000000000})
    try {
      await does((passed) => t.mock.timers.tick(passed * 1000))
    } finally {
      t.mock.timers.reset()
    }
  }

  test("each step of a sign-up it refuses says how long it said to wait, and holds its button as long", async (t) => {
    for (const [path, wait] of STEPS) {
      await waiting(t, async (pass) => {
        const net = world()
        const asked = counted(net)
        const {doc, at} = await naming(net)
        await at("create").click()
        net.refuseOnce(path, wait)
        await at("saved").click()
        assert.deepEqual([at("working").hidden, at("working-error").textContent, at("retry").hidden, at("retry")["aria-disabled"]], [false, seconds(wait), false, "true"], path)
        assert.equal(doc.activeElement, at("working-error"), path)
        const before = asked(path)
        pass(wait - 0.001)
        await at("retry").click()
        assert.deepEqual([asked(path), at("working-error").textContent, at("retry").hidden], [before, seconds(1), false], `${path}: a press before then asks nothing, and says what is left`)
        pass(0.001)
        assert.deepEqual([at("retry")["aria-disabled"], at("working-error").textContent], [undefined, "You can try again now."], path)
        await at("retry").click()
        assert.deepEqual([at("done").hidden, net.handles.size], [false, 1], `${path}: goes on once it is over`)
      })
    }
  })

  // What the account service answers a write with that it cannot take, as directory_wire.json has it.
  const capacity = (exhausted, wait) => [503, {error: "capacity", exhausted}, wait ? {"retry-after": String(wait)} : {}]

  test("a service that cannot answer now is not taken for a lost connection, and the same bytes are sent again", async () => {
    for (const answer of [[503, {error: "unavailable"}, {"retry-after": "1"}], [502, "<html>Bad gateway</html>"], [500, {error: "corrupt"}]]) {
      const net = world()
      const {env, code, identifier} = await accountWithPasskey(net)
      const recovery = await Recovery.open(env, await here(env), code)
      const path = `/directory/v1/${identifier}/append`
      const {key} = await recovery.drawCode()
      net.answerOnce(path, ...answer)
      const error = await recovery.addCode(key).then(() => assert.fail("landed"), (caught) => caught)
      assert.ok(error instanceof Unreachable)
      assert.equal(words(error), "CYFR couldn't answer just now. Try again in a moment.")
      const {entry} = recovery.pending
      await recovery.submit()
      assert.equal(jcs(net.logs.get(identifier).at(-1)), jcs(entry))
    }
    assert.equal(words(new Unreachable()), "CYFR could not be reached. Check your connection and try again.")
  })

  test("a change past what an account may have in a day, or that the service has no room for, did not land and says for how long", async () => {
    const full = "CYFR has no room for this now. Try again later."
    for (const [answer, said] of [
      [capacity("writes", 1500), "Too many tries. Try again in 25 minutes."],
      [capacity("writes", 30000), "Too many tries. Come back later."],
      [capacity("writes", 24 * 60 * 60 + 1), "Too many tries. Come back later."],
      [capacity("writes"), "Too many tries. Come back later."],
      [capacity("log_bytes", 60), full],
      [capacity("identities", 60), full]
    ]) {
      const net = world()
      const {env, code, identifier} = await accountWithPasskey(net)
      const recovery = await Recovery.open(env, await here(env), code)
      net.answerOnce(`/directory/v1/${identifier}/append`, ...answer)
      const error = await recovery.addCode((await recovery.drawCode()).key).then(() => assert.fail("landed"), (caught) => caught)
      assert.equal(words(error), said)
      assert.equal(recovery.pending === null, said === full, "what is refused for a time alone is kept")
    }
  })

  test("the new page holds its button for the account's day, and goes on with what it kept", async (t) => {
    await waiting(t, async (pass) => {
      const net = world()
      const {at} = await naming(net)
      await at("create").click()
      net.answerOnce("/directory/v1/register", ...capacity("writes", 120))
      await at("saved").click()
      assert.deepEqual([at("working-error").textContent, at("retry")["aria-disabled"]], ["Too many tries. Try again in 2 minutes.", "true"])
      pass(120)
      net.answerOnce("/directory/v1/register", ...capacity("identities", 60))
      await at("retry").click()
      assert.deepEqual([at("working-error").textContent, at("retry").hidden, at("retry")["aria-disabled"]], ["CYFR has no room for this now. Try again later.", false, undefined])
      await at("retry").click()
      assert.deepEqual([at("done").hidden, net.handles.size], [false, 1])
    })
  })

  test("the wait of each step holds in the page loaded again and in a tab opened before it, whose typed code is used once it is over", async (t) => {
    for (const [path] of STEPS) {
      for (const already of [false, true]) {
        await waiting(t, async (pass) => {
          const what = `${path}, ${already ? "a tab opened before" : "loaded again"}`
          const net = world()
          const asked = counted(net)
          const {at, storage} = await naming(net)
          await at("create").click()
          const code = codeOn(at)
          net.refuseOnce("/directory/v1/register", null)
          await at("saved").click()
          let other = already ? await opened(net, storage) : null
          net.refuseOnce(path, 30)
          await at("retry").click()
          assert.equal(at("working-error").textContent, seconds(30), what)
          const before = asked(path)
          pass(10)
          other ??= await opened(net, storage)
          assert.equal(other.at("resume").hidden, false, what)
          other.at("resume-code").value = code
          await other.at("resume-continue").click()
          assert.deepEqual([other.at("working-error").textContent, other.at("retry").hidden, other.at("retry")["aria-disabled"]], [seconds(20), false, "true"], what)
          await other.at("retry").click()
          pass(19.999)
          await other.at("retry").click()
          // The name is looked up before the terms and the claim are sent, which is a request of its own.
          assert.equal(asked(path), before, `${what}: nothing is sent before then`)
          pass(0.001)
          await other.at("retry").click()
          assert.deepEqual([other.at("done").hidden, net.handles.size, attempts(storage).list()], [false, 1, []], what)
        })
      }
    }
  })

  test("another name it does not look up yet is not looked up before then in the page loaded again", async (t) => {
    await waiting(t, async (pass) => {
      const net = world()
      const asked = counted(net)
      const {at, storage} = await naming(net)
      await at("create").click()
      const code = codeOn(at)
      net.handles.set("alice", `per_${"1".repeat(64)}`)
      await at("saved").click()
      at("rename-name").value = "bob"
      net.refuseOnce("/v1/handles/", 30)
      await at("rename-submit").click()
      assert.deepEqual([at("rename-error").textContent, at("rename-name").value], [seconds(30), "bob"])
      const before = asked("/v1/handles/")
      const again = await opened(net, storage)
      again.at("resume-code").value = code
      await again.at("resume-continue").click()
      assert.deepEqual([again.at("working-error").textContent, asked("/v1/handles/")], [seconds(30), before])
      pass(30)
      await at("rename-submit").click()
      assert.deepEqual([at("done").hidden, net.handles.has("bob")], [false, true])
    })
  })

  test("one tab's saving takes no wait of another's away, and another sign-up has none of it", () => {
    const storage = memoryStorage()
    const [one, two] = [attempts(storage, () => 5), attempts(storage, () => 5)]
    const made = {identifier: "per_a", created_at: 1}
    one.save({...made, waits: {register: 90, claim: 10}})
    two.save({...made, step: "append", waits: {claim: 20, register: 40}})
    two.save({...made, step: "name"})
    assert.deepEqual([one.waits("per_a"), one.waits("per_b"), one.list()[0].step], [{register: 90, claim: 20}, {}, "name"])
  })

  test("a wait no longer than an hour is held for, a longer one says to come back, and one longer than a sign-up lives is not believed", async (t) => {
    const minute = "Too many tries. Wait a minute and try again."
    const later = "Too many tries. Come back later."
    const cases = [[3600, "Too many tries. Try again in 60 minutes.", "true"], [3601, later], [86_400, later], [86_401, minute], [999_999, minute], [10_000_000, minute]]
    for (const none of [null, 0, -5, "soon", "Wed, 21 Oct 2026 07:28:00 GMT", "1e3", "9".repeat(400)]) cases.push([none, minute])
    for (const [wait, said, held] of cases) {
      await waiting(t, async (pass) => {
        const net = world()
        const {at, storage} = await naming(net)
        await at("create").click()
        const code = codeOn(at)
        net.refuseOnce(ROUTES["policy.accept"], wait)
        await at("saved").click()
        assert.deepEqual([at("working-error").textContent, at("retry")["aria-disabled"]], [said, held], String(wait))
        if (held) return
        // Nor once no more than an hour of it is left.
        pass(10)
        const again = await opened(net, storage)
        again.at("resume-code").value = code
        await again.at("resume-continue").click()
        assert.equal(again.at("done").hidden, false, `${wait}: and the page loaded again is not held either`)
      })
    }
  })

  test("a wait kept by a clock that has since been set back holds nothing", async (t) => {
    await waiting(t, async () => {
      const net = world()
      const {at, storage} = await naming(net)
      await at("create").click()
      const code = codeOn(at)
      net.refuseOnce("/directory/v1/register", 60)
      await at("saved").click()
      t.mock.timers.setTime(1790000000000 - 2 * 3600 * 1000)
      const again = await opened(net, storage)
      again.at("resume-code").value = code
      await again.at("resume-continue").click()
      assert.equal(again.at("done").hidden, false)
    })
  })

  test("a name it does not look up yet holds That's me, and nothing else of the page", async (t) => {
    await waiting(t, async (pass) => {
      const net = world()
      const {at} = await naming(net)
      net.refuseOnce("/v1/handles/", 5)
      await at("create").click()
      assert.deepEqual([at("choose-error").textContent, at("create")["aria-disabled"], at("resume-new").disabled], [seconds(5), "true", false])
      pass(2)
      await at("create").click()
      assert.deepEqual([at("choose").hidden, at("choose-error").textContent], [false, seconds(3)])
      pass(3)
      assert.equal(at("choose-error").textContent, "You can try again now.")
      await at("create").click()
      assert.deepEqual([at("show-code").hidden, at("choose-error").hidden], [false, true])
    })
  })

  test("a wait is told in the unit a person reads it in, and never as less than it is", () => {
    const told = (wait) => words(new Refusal("rate_limited", {wait})).match(/again in (.*)\.$/)[1]
    assert.deepEqual([1, 90, 91, 3600].map(told), ["1 second", "90 seconds", "2 minutes", "60 minutes"])
  })

  test("the end of a wait takes nothing away that the page said since", async (t) => {
    await waiting(t, async (pass) => {
      const doc = documentFor("recover")
      const at = (id) => doc.getElementById(id)
      const refuses = (id, reason, detail) => attempt(doc, at(id), "account-error", () => Promise.reject(new Refusal(reason, detail)))
      await refuses("add-code", "rate_limited", {wait: 5})
      await refuses("add-passkey", "gone", {wait: 9})
      assert.deepEqual([at("add-code")["aria-disabled"], at("add-passkey")["aria-disabled"]], ["true", undefined], "another button's work leaves it held, and another refusal holds nothing")
      pass(5)
      assert.deepEqual([at("add-code")["aria-disabled"], at("account-error").textContent], [undefined, "This account no longer exists."])
    })
  })

  // The recovery page of an account, opened by its code, and a check that a
  // code recovers the account.
  async function recovering(net) {
    const account = await accountWithPasskey(net)
    const doc = documentFor("recover")
    const at = (id) => doc.getElementById(id)
    // What carries the page's requests, which a test cuts.
    const line = {fetch: account.env.fetch}
    account.env.fetch = (...request) => line.fetch(...request)
    await recoveryRun(doc, account.env)
    at("code-input").value = account.code
    const opens = async (code) => Recovery.open(account.env, await here(account.env), code).then(() => true, ({reason}) => reason)
    return {...account, doc, at, opens, line, append: `/directory/v1/${account.identifier}/append`}
  }
  const MAY = "Keep both recovery codes until this is done. The new one may not work yet."

  test("a new recovery code whose change it refuses is finished by Try again, and no other is given meanwhile", async (t) => {
    for (const first of ["add-code", "replace"]) {
      for (const refusedAt of ["append", "read"]) {
        await waiting(t, async (pass) => {
          const what = `${first}, at its ${refusedAt}`
          const net = world()
          const {at, opens, code, append, identifier} = await recovering(net)
          await at("enter-code").click()
          await presses(at, first)
          const saved = codeOn(at)
          net.refuseOnce(refusedAt === "append" ? append : `/directory/v1/${identifier}`, 60)
          at("saved").click()
          await until(() => !at("retry").hidden)
          assert.deepEqual([at("account-error").textContent, at("code-note").textContent, at("retry")["aria-disabled"]], [seconds(60), MAY, "true"], what)
          assert.equal(await opens(saved), "code_replaced", what)
          pass(20)
          for (const other of ["add-code", "replace", "add-passkey"]) {
            await at(other).click()
            assert.deepEqual([at("show-code").hidden, at("account-error").textContent], [true, seconds(40)], `${what}: ${other} is refused with a word`)
          }
          at("keys").children[0].children[1].click()
          await at("keys").children[0].children[2].click()
          await at("retry").click()
          assert.equal(net.logs.get(identifier).length, 2, `${what}: nothing is sent before then`)
          pass(40)
          assert.equal(at("retry")["aria-disabled"], undefined, what)
          await at("add-code").click()
          assert.deepEqual([at("show-code").hidden, at("account-error").textContent], [true, "Press Try again first."], what)
          await at("retry").click()
          assert.deepEqual([at("account-error").textContent, at("code-note").textContent, at("retry").hidden, net.logs.get(identifier).length], ["", "", true, 3], what)
          assert.deepEqual([await opens(saved), await opens(code)], [true, first === "add-code" ? true : "code_replaced"], `${what}: the code saved works`)
          // The next one is given as ever, and works too.
          await at("add-code").click()
          const next = codeOn(at)
          at("saved").click()
          await until(() => net.logs.get(identifier).length === 4 && !at("account").hidden && !at("add-code").disabled)
          assert.equal(await opens(next), true, what)
        })
      }
    }
  })

  // Whoever is here has mostly nothing but the code: told to throw it away too soon, nobody could bring them back.
  test("nobody is told to throw a recovery code away before the page has seen that everything is replaced", async () => {
    const net = world()
    const {at, opens, code, line, doc} = await recovering(net)
    await at("enter-code").click()
    await presses(at, "replace")
    assert.match(at("old-code").textContent, /^Keep your old code until this page says that everything is replaced\./)
    const saved = codeOn(at)
    const {fetch} = line
    const tellsToThrow = () => ["throw", "Throw"].flatMap((word) => doc.written(word))
    line.fetch = async () => Promise.reject(new TypeError("network"))
    at("saved").click()
    await until(() => !at("retry").hidden)
    line.fetch = fetch
    assert.deepEqual([await opens(code), await opens(saved)], [true, "code_replaced"], "the old one is the one that works")
    assert.deepEqual([at("code-note").textContent, tellsToThrow()], [MAY, []])
    await at("retry").click()
    assert.deepEqual([await opens(code), await opens(saved)], ["code_replaced", true])
    assert.deepEqual([at("code-note").hidden, tellsToThrow()], [true, ["added-note"]])
  })

  test("a new recovery code whose change is refused for good, or was not answered for, is said to be so", async () => {
    const net = world()
    const {at, opens, append, identifier, line} = await recovering(net)
    await at("enter-code").click()
    await at("add-code").click()
    const lost = codeOn(at)
    const {fetch} = line
    line.fetch = async () => Promise.reject(new TypeError("network"))
    at("saved").click()
    await until(() => !at("retry").hidden)
    assert.deepEqual([at("account-error").textContent, at("code-note").textContent, at("retry")["aria-disabled"]], ["CYFR could not be reached. Check your connection and try again.", MAY, undefined])
    line.fetch = fetch
    await at("retry").click()
    assert.deepEqual([await opens(lost), at("code-note").hidden], [true, true])

    await at("add-code").click()
    const dropped = codeOn(at)
    // Another change lands between this one's read and its append.
    line.fetch = async (url, init) => {
      if (!url.endsWith(append)) return fetch(url, init)
      line.fetch = fetch
      return {status: 409, headers: new Headers(), text: async () => JSON.stringify({error: "stale_head", head: "sha256:" + "0".repeat(64)})}
    }
    at("saved").click()
    await until(() => !at("code-note").hidden)
    assert.deepEqual([at("code-note").textContent, at("retry").hidden, await opens(dropped)], ["Your new recovery code does not work. Make another.", true, "code_replaced"])
    await until(() => !at("add-code").disabled)
    await at("add-code").click()
    const made = codeOn(at)
    at("saved").click()
    await until(() => net.logs.get(identifier).length === 4 && at("code-note").hidden)
    assert.equal(await opens(made), true)
  })

  test("a new recovery code whose change another tab overtook during the wait is refused for good, and the page gives another that works", async (t) => {
    for (const first of ["add-code", "replace"]) {
      for (const then of ["add-code", "replace"]) {
        await waiting(t, async (pass) => {
          const what = `${first}, then ${then}`
          const net = world()
          const {env, at, opens, code, append, identifier} = await recovering(net)
          const entries = () => net.logs.get(identifier).length
          await at("enter-code").click()
          await presses(at, first)
          const overtaken = codeOn(at)
          net.refuseOnce(append, 60)
          at("saved").click()
          await until(() => !at("retry").hidden)

          const other = documentFor("recover")
          const there = (id) => other.getElementById(id)
          await recoveryRun(other, env)
          there("code-input").value = code
          await there("enter-code").click()
          await there("add-code").click()
          const theirs = codeOn(there)
          there("saved").click()
          await until(() => entries() === 3 && !there("add-code").disabled)

          pass(60)
          at("retry").focus()
          await at("retry").click()
          const shown = () => [at("account-error").textContent, at("code-note").textContent, at("retry").hidden]
          assert.deepEqual(shown(), ["Your account changed meanwhile. Start again.", "Your new recovery code does not work. Make another.", true], what)
          assert.deepEqual([await opens(overtaken), await opens(theirs), entries()], ["code_replaced", true, 3], what)
          assert.deepEqual(["add-code", "replace", "add-passkey"].map((id) => [at(id).disabled, at(id)["aria-disabled"]]), Array(3).fill([false, undefined]), what)

          await presses(at, then)
          assert.equal(at("show-code").hidden, false, `${what}: another code is given`)
          const made = codeOn(at)
          at("saved").click()
          await until(() => entries() === 4 && !at("add-code").disabled)
          assert.deepEqual(shown(), ["", "", true], what)
          assert.deepEqual([await opens(made), await opens(theirs)], [true, then === "add-code" ? true : "code_replaced"], `${what}: and works`)
        })
      }
    }
  })

  test("a recovery code typed while it waits stays typed, is refused with a word, and opens the account after", async (t) => {
    await waiting(t, async (pass) => {
      const net = world()
      const {at, code, identifier} = await recovering(net)
      net.refuseOnce(`/directory/v1/${identifier}`, 20)
      await at("enter-code").click()
      assert.deepEqual([at("enter-error").textContent, at("enter-code")["aria-disabled"]], [seconds(20), "true"])
      pass(15)
      at("code-input").value = ` ${code} `
      await at("enter-code").click()
      assert.deepEqual([at("enter-error").textContent, at("code-input").value, at("account").hidden], [seconds(5), ` ${code} `, true])
      pass(5)
      await at("enter-code").click()
      assert.deepEqual([at("account").hidden, at("code-input").value], [false, ""])
    })
  })

  test("a passkey it does not add yet is added after the wait, and no second one is made", async (t) => {
    for (const page of ["recover", "devices"]) {
      await waiting(t, async (pass) => {
        const net = world()
        const {env, passkey, code, identifier} = await accountWithPasskey(net)
        const doc = documentFor(page)
        const at = (id) => doc.getElementById(id)
        const maker = await authenticator(identity.keys.passkey_2, null)
        passkey.create = (options) => (passkey.calls.push({create: options}), maker.create(options))
        await {recover: recoveryRun, devices: devicesRun}[page](doc, env)
        if (page === "recover") at("code-input").value = code
        await at(page === "recover" ? "enter-code" : "open").click()
        net.refuseOnce(`/directory/v1/${identifier}/append`, 30)
        const made = () => passkey.calls.filter(({create}) => create).length
        const before = made()
        await at("add-passkey").click()
        await at("add-passkey").click()
        pass(30)
        assert.deepEqual([made(), net.logs.get(identifier).length], [before + 1, 2], page)
        await at(page === "recover" ? "retry" : "add-passkey").click()
        assert.deepEqual([made(), net.logs.get(identifier).length], [before + 1, 3], page)
      })
    }
  })
})

test("a field left empty is asked for, and not told that it is wrong", async () => {
  const env = environment(null, world())
  const recover = documentFor("recover")
  await recoveryRun(recover, env)
  const says = async (typed) => {
    recover.getElementById("code-input").value = typed
    await recover.getElementById("enter-code").click()
    return recover.getElementById("enter-error").textContent
  }
  for (const typed of ["", " \n"]) assert.equal(await says(typed), "Type your recovery code.")
  assert.match(await says("a b"), /^That is not a recovery code\./)
  // The new page's own two, by what they are made of.
  const creation = await Creation.open(env)
  await assert.rejects(creation.check(" "), (error) => assert.equal(words(error), "Type your @name.") ?? true)
  await assert.rejects(creation.check("a b"), {reason: "name_invalid"})
  assert.equal(await creation.check(" Alice "), "alice")
  await assert.rejects(creation.resume([], ""), {reason: "code_empty"})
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
const termsAnswer = () => ({status: 200, headers: new Headers(), text: async () => JSON.stringify(TERMS)})
const settled = () => new Promise((resolve) => setImmediate(resolve))
/** Waits, a few seconds at most, for `check` to hold. */
async function until(check) {
  for (const by = Date.now() + 5000; !check() && Date.now() < by; ) await settled()
}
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
    for (const answer of [() => ({status: 404, headers: new Headers(), text: async () => "{}"}), () => ({status: 200, headers: new Headers(), text: async () => "<html>"}), () => Promise.reject(new TypeError("network"))]) {
      const doc = documentFor("new")
      await createdRun(doc, servingTerms({...environment(null, world()), location: {hash: ""}}, answer))
      await settled()
      assert.equal(doc.getElementById("terms").hidden, true)
      assert.deepEqual(doc.getElementById("terms").children, [])
      assert.equal(doc.getElementById("policy-link").href, `${ORIGIN}/terms`)
      assert.equal(doc.getElementById("policy-version").textContent, ", version v1")
    }
  })

  test("says which of the two That's me waits for, and speaks of no terms where there are none to accept", async () => {
    const NAME = "Type your @name to go on."
    const opened = async (policy, hash) => {
      const doc = documentFor("new")
      await createdRun(doc, servingTerms({...environment(null, world({policy})), location: {hash}}, termsAnswer))
      const waits = doc.getElementById("create-waits")
      return {
        shown: () => [doc.getElementById("create").disabled, waits.hidden ? "" : waits.textContent],
        type: (name) => ((doc.getElementById("name").value = name), doc.getElementById("name").handlers.input()),
        accept: (is) => ((doc.getElementById("accept").checked = is), doc.getElementById("accept").handlers.change())
      }
    }
    const page = await opened(undefined, "#name=alice")
    assert.deepEqual(page.shown(), [true, "Accept the terms to go on."])
    page.accept(true)
    assert.deepEqual(page.shown(), [false, ""])
    page.type(" ")
    assert.deepEqual(page.shown(), [true, NAME])
    page.accept(false)
    assert.deepEqual(page.shown(), [true, NAME])
    page.type("alice")
    assert.deepEqual(page.shown(), [true, "Accept the terms to go on."])
    const without = await opened(null, "")
    assert.deepEqual(without.shown(), [true, NAME])
    without.type("alice")
    assert.deepEqual(without.shown(), [false, ""])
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
    const policy = {version: "v1", url: `${ORIGIN}/terms`}
    const net = world({policy})
    const env = servingTerms({...environment(passkey, net), location: {hash: ""}}, termsAnswer)
    await createdRun(doc, env)
    await settled()
    policy.version = "v2"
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
    assert.equal(doc.getElementById("policy-again-version").textContent, ", version v2")
    assert.equal(net.handles.size, 0)
    doc.getElementById("accept-again").checked = true
    doc.getElementById("accept-again").handlers.change()
    await doc.getElementById("policy-again-submit").click()
    await settled()
    assert.deepEqual([...net.handles.keys()], ["alice"], "the terms shown are the ones accepted, and the account is finished")
  })

  // "That's me" and "I saved it" on a page whose terms change once they were
  // accepted: it stands at the question for the new ones. Answers the code.
  async function changedMeanwhile(doc, env, policy) {
    await createdRun(doc, env)
    await settled()
    doc.getElementById("name").value = "alice"
    doc.getElementById("accept").checked = true
    doc.getElementById("accept").handlers.change()
    await doc.getElementById("create").click()
    const code = text(doc.getElementById("code"))
    policy.version = "v2"
    await doc.getElementById("saved").click()
    await settled()
    assert.equal(doc.getElementById("policy-again").hidden, false)
    return code
  }
  const accepting = (net) => net.sent.filter((request) => request.operation === "policy.accept").map((request) => request.body.policy_version)

  test("shows a version's digest short, and accepts it whole", async () => {
    const version = `v2-${"1f0c9a2b".repeat(8)}`
    const doc = documentFor("new")
    const net = world({policy: {version, url: `${ORIGIN}/terms`}})
    const env = servingTerms({...environment(await authenticator(identity.keys.passkey_1, null), net), location: {hash: ""}}, termsAnswer)
    await createdRun(doc, env)
    await settled()
    assert.equal(doc.getElementById("policy-version").textContent, ", version v2-1f0c9a2b")
    doc.getElementById("name").value = "alice"
    doc.getElementById("accept").checked = true
    doc.getElementById("accept").handlers.change()
    await doc.getElementById("create").click()
    await doc.getElementById("saved").click()
    await settled()
    assert.deepEqual(accepting(net), [version])
    assert.deepEqual([...net.handles.keys()], ["alice"])
  })

  test("asks with an empty box after every change, and accepts nothing while it is empty", async () => {
    const doc = documentFor("new")
    const policy = {version: "v1", url: `${ORIGIN}/terms`}
    const net = world({policy})
    const env = servingTerms({...environment(await authenticator(identity.keys.passkey_1, null), net), location: {hash: ""}}, termsAnswer)
    await changedMeanwhile(doc, env, policy)
    const box = doc.getElementById("accept-again")
    const button = doc.getElementById("policy-again-submit")
    for (const [shown, next] of [["v2", "v3"], ["v3", "v4"], ["v4", "v4"]]) {
      const asked = accepting(net)
      assert.equal(doc.getElementById("policy-again").hidden, false)
      assert.equal(doc.getElementById("policy-again-version").textContent, `, version ${shown}`)
      assert.equal(box.checked, false, `the box for ${shown} is empty`)
      assert.equal(button.disabled, true, `the button for ${shown} waits for it`)
      await button.handlers.click()
      await settled()
      assert.deepEqual(accepting(net), asked, `${shown} is not accepted while the box is empty`)
      box.checked = true
      box.handlers.change()
      assert.equal(button.disabled, false)
      policy.version = next
      await button.click()
      await settled()
    }
    assert.deepEqual(accepting(net), ["v1", "v2", "v3", "v4"])
    assert.deepEqual([...net.handles.keys()], ["alice"])
  })

  test("goes on with the same account for whoever left at the question", async () => {
    const policy = {version: "v1", url: `${ORIGIN}/terms`}
    const net = world({policy})
    const storage = memoryStorage()
    const passkey = await authenticator(identity.keys.passkey_1, null)
    const opened = (now) => servingTerms({...environment(passkey, net, {storage, now}), location: {hash: ""}}, termsAnswer)
    const start = 1790000000000
    const code = await changedMeanwhile(documentFor("new"), opened(start), policy)
    assert.equal(net.logs.size, 1, "the account is registered, and has no name")
    assert.equal(net.handles.size, 0)

    const doc = documentFor("new")
    await createdRun(doc, opened(start + 23 * 60 * 60 * 1000))
    await settled()
    assert.equal(doc.getElementById("resume").hidden, false, "the page offers to go on")
    assert.equal(doc.getElementById("resume-name").textContent, "@alice")
    doc.getElementById("resume-code").value = code
    await doc.getElementById("resume-continue").click()
    await settled()
    assert.equal(doc.getElementById("policy-again").hidden, false, "and asks for the terms now current")
    assert.equal(doc.getElementById("policy-again-version").textContent, ", version v2")
    assert.equal(doc.getElementById("accept-again").checked, false)
    assert.equal(doc.getElementById("policy-again-submit").disabled, true)
    doc.getElementById("accept-again").checked = true
    doc.getElementById("accept-again").handlers.change()
    await doc.getElementById("policy-again-submit").click()
    await settled()
    assert.equal(doc.getElementById("done").hidden, false)
    assert.equal(net.logs.size, 1, "no second account")
    assert.deepEqual([...net.handles], [["alice", [...net.logs.keys()][0]]])
    assert.deepEqual(attempts(storage).list(), [], "nothing is left to go on with")
  })
})

// The recovery page opened by the sign page with a CYFR's request `name`,
// in a browser holding passkey_1, the account's, that makes passkey_2, the
// code typed: what its sections and the browser's two ceremonies then say.
async function recovering(name = "sign_in", {wrap = (env) => env, prepare = () => {}, request = name === "confirm" ? changes.cases[1].request : signIn.requests[name].request, hash = `#request=${fragment(request)}`} = {}) {
  const net = world()
  const account = await accountWithPasskey(net)
  const browser = await holdingAndMaking(account.identifier)
  const made = await authenticator(identity.keys.passkey_2, account.identifier)
  browser.assert = async (options) => {
    browser.calls.push({assert: options})
    return made.assert(options)
  }
  prepare(net)
  const went = []
  const env = recordingPosts(
    wrap({...account.env, passkeys: browser, location: {hash}, navigate: (url) => went.push(url)})
  )
  env.clock.now = request.expires_at - 60000
  const doc = documentFor("recover")
  await recoveryRun(doc, env)
  doc.getElementById("code-input").value = account.code
  await doc.getElementById("enter-code").click()
  const shown = () => doc.querySelectorAll().filter((section) => !section.hidden).map((section) => section.id)
  const text = (id) => doc.getElementById(id).textContent
  return {...account, net, env, browser, doc, went, request, shown, text, press: (id) => doc.getElementById(id).click()}
}

// The recovery page signs a confirmation too, with the passkey it made: what
// it shows where that passkey is made and where it is used is the change and
// its facts, as the sign page's, and a record that is not the one the
// request signs opens nothing.
test("the recovery page draws the change a confirmation signs with its facts, and refuses a record that is not it", async () => {
  const words = JSON.parse(readFileSync(new URL("../../../contracts/vectors/confirm_words.json", import.meta.url), "utf8"))
  for (const c of words.cases) {
    if (c.refused) {
      const doc = documentFor("recover")
      await recoveryRun(doc, {...environment(null, world()), now: () => c.request.expires_at - 1, location: {hash: `#request=${fragment(c.request)}`}})
      assert.deepEqual([doc.getElementById("refused").hidden, doc.getElementById("enter").hidden], [false, true], c.name)
      continue
    }
    const {doc, shown, press} = await recovering("confirm", {request: c.request})
    assert.deepEqual(shown(), ["make"], c.name)
    assert.deepEqual(drawn(doc, "make-what"), {what: c.says, facts: c.facts}, c.name)
    await press("make-passkey")
    assert.deepEqual(shown(), ["added"], c.name)
    assert.deepEqual(drawn(doc, "added-what"), {what: c.says, facts: c.facts}, c.name)
  }
})

const changes = JSON.parse(readFileSync(new URL("../../../contracts/vectors/confirm_words.json", import.meta.url), "utf8"))

test("the sign page names who asks and gets the answer, beside what is asked, whatever is asked", async () => {
  const changed = changes.cases[1]
  const asks = {sign_in: [signIn.requests.sign_in.request, (at) => `Sign in to ${at}`], confirm: [changed.request, () => changed.says]}
  for (const [name, [asking, asked]] of Object.entries(asks)) {
    const audience = "https://evil.example"
    const request = {...asking, audience, return: `${audience}/login`}
    const draw = async (request) => {
      const doc = documentFor("sign")
      await run_sign(doc, {...environment(null, world()), now: () => 0, location: {hash: `#${fragment(request)}`}})
      return [doc.getElementById("what").textContent, doc.getElementById("what-by").textContent]
    }
    const by = (who) => `Asked by ${who}, where your answer goes. Close this page if you did not expect that.`
    // By its address, whatever that is: the name it has by its private link says nothing of where it is, or whose.
    for (const at of [audience, "http://localhost:4000", "http://h-abcdefghijklmn23.localhost:4000"])
      assert.deepEqual(await draw({...request, audience: at, return: `${at}/login`}), [asked(at), by(at)], name)
  }
})

test("an address a page names wraps, so its end, which tells a stranger's, is never off a narrow screen", () => {
  const read = (name) => readFileSync(new URL(`../src/${name}`, import.meta.url), "utf8")
  assert.match(read("account.css"), /\.account \{\s*overflow-wrap: anywhere;/)
  assert.match(read("account.css"), /a\.button \{[^}]*overflow-wrap: anywhere;/, "the way back's too")
  assert.match(read("account.css"), /\.ways \{[^}]*minmax\(min\(14rem, 100%\), 1fr\)/, "nor are the ways on, however large the text is")
  for (const [page, ids] of [["sign", ["what", "what-by"]], ["recover", ["make-what", "make-what-by", "added-what", "added-what-by"]], ["new", ["return-what", "return-what-by"]]]) {
    for (const id of ids) assert.match(read(`${page}.html`), new RegExp(`<\\w+ class="account" id="${id}">`), id)
  }
})

test("the service worker keeps each page of its own build under its address alone, whatever its fragment holds, and serves it with no network", async () => {
  const bare = (url) => url.split("#")[0]
  const kept = new Map()
  const cache = {
    put: async (url, response) => kept.set(url, response),
    match: async (url) => [...kept].find(([key]) => bare(key) === bare(url))?.[1]
  }
  const heard = {}
  const scope = `${ORIGIN}/account/`
  const worker = {location: {origin: ORIGIN}, registration: {scope}, addEventListener: (type, then) => (heard[type] = then)}
  const {fetch} = globalThis
  Object.assign(globalThis, {self: worker, caches: {open: async () => cache}})
  const asked = async (url) => {
    let answer
    heard.fetch({request: {method: "GET", url}, respondWith: (response) => (answer = response)})
    return (await answer)?.body
  }
  const answers = (body, more) => ({ok: true, redirected: false, body, text: async () => body, clone: () => answers(body, more), ...more})
  let names = [`cyfr-account-${BUILD}`, "cyfr-account-v1", "another's"]
  Object.assign(globalThis.caches, {keys: async () => names, delete: async (name) => (names = names.filter((one) => one !== name))})
  Object.assign(worker, {skipWaiting: async () => {}, clients: {claim: async () => {}}})
  const done = async (type) => {
    let waited
    heard[type]({waitUntil: (is) => (waited = is)})
    await waited
  }
  try {
    await import("../src/sw.js")
    // One file of another build, one that is not there or one that never comes, and the worker of before stays with its set.
    const all = ["new", "sign", "device", "recover", "devices", "publishing", "account.js", "account.css"]
    const never = () => {
      throw new TypeError("network")
    }
    for (const lacks of [() => answers("of another build"), () => answers(BUILD, {ok: false}), () => answers(BUILD, {redirected: true}), never]) {
      for (const file of all) {
        globalThis.fetch = async (url) => (url.endsWith(`/${file}`) ? lacks() : answers(`${BUILD} ${url}`))
        await assert.rejects(done("install"), file)
      }
    }
    kept.clear()
    globalThis.fetch = async (url) => answers(`${BUILD} ${url}`)
    await done("install")
    assert.deepEqual([...kept.keys()], all.map((file) => scope + file))
    await done("activate")
    assert.deepEqual(names, [`cyfr-account-${BUILD}`, "another's"])
    kept.clear()
    globalThis.fetch = async () => answers("of another build")
    assert.equal(await asked(`${scope}new`), "of another build")
    assert.equal(kept.size, 0)
    const pages = ["new", "sign", "device", "recover", "devices", "publishing"]
    for (const page of pages) {
      globalThis.fetch = async () => answers(`${BUILD} ${page}`)
      assert.equal(await asked(`${scope}${page}#attempt=secret`), `${BUILD} ${page}`)
    }
    assert.deepEqual([...kept.keys()], pages.map((page) => scope + page))
    globalThis.fetch = async () => {
      throw new TypeError("network")
    }
    for (const page of pages) assert.equal(await asked(`${scope}${page}#another`), `${BUILD} ${page}`)
  } finally {
    delete globalThis.self
    delete globalThis.caches
    globalThis.fetch = fetch
  }
})

describe("/account/recover on the way to a CYFR", () => {
  const ceremonies = ({calls}) => calls.map((call) => Object.keys(call)[0])
  const answered = (url) => parseFragment(url.split("#")[1])

  test("names the account and what is asked, makes a passkey, and answers with it alone: a sign-in at once, a change where it says what is signed", async () => {
    const asks = {sign_in: "Sign in to https://alice.example", confirm: changes.cases[1].says}
    for (const [name, asked] of Object.entries(asks)) {
      const {browser, went, request, identifier, net, shown, text, press} = await recovering(name)
      const by = "Asked by https://alice.example, where your answer goes. Close this page if you did not expect that."
      assert.deepEqual([text("make-what-by"), text("added-what-by")], [by, by], name)
      assert.deepEqual(shown(), ["make"], "never the account's own page")
      assert.equal(text("make-name"), "@alice")
      assert.equal(text("make-what"), asked)
      await press("make-passkey")
      if (name !== "sign_in") {
        assert.deepEqual([went, ceremonies(browser), shown()], [[], ["create"], ["added"]], name)
        assert.equal(text("added-what"), asked)
        await press("continue")
      }
      assert.deepEqual(ceremonies(browser), ["create", "assert"])
      assert.equal(browser.calls[0].create.name, "@alice")
      assert.deepEqual(browser.calls[1].assert.allow.map(b64), [identity.keys.passkey_2.credential_id], name)
      assert.equal(b64(browser.calls[1].assert.challenge), b64(await digest(request)), name)
      assert.equal(went.length, 1)
      assert.ok(went[0].startsWith(`${request.return}#`))
      const answer = answered(went[0])
      assert.deepEqual([answer.identifier, answer.credential_id], [identifier, identity.keys.passkey_2.credential_id])
      assert.equal(net.logs.get(identifier).at(-1).key.kid, identity.keys.passkey_2.kid)
    }
  })

  test("the app's sign-in goes through it: it names the account, makes a passkey, and goes back to the device page with the request", async () => {
    const text = asks(identity.keys.device_1)
    const storage = memoryStorage()
    const {browser, went, net, identifier, shown, text: said, press} = await recovering("sign_in", {hash: `#device=${text}`, wrap: (env) => ({...env, storage})})
    assert.deepEqual([shown(), said("make-name"), said("make-what")], [["make"], "@alice", "Sign in to the CYFR app"])
    const {create} = browser
    browser.create = async () => {
      throw Object.assign(new Error("closed"), {name: "NotAllowedError"})
    }
    await press("make-passkey")
    assert.deepEqual([shown(), went, said("make-error") !== ""], [["make"], [], true], "not before a passkey is made")
    browser.create = create
    await press("make-passkey")
    assert.deepEqual([went, ceremonies(browser)], [[`device#${text}`], ["create"]])
    assert.equal(net.logs.get(identifier).at(-1).key.kid, identity.keys.passkey_2.kid)
    assert.deepEqual(remembered(storage).account(), {identifier, key: {credential_id: identity.keys.passkey_2.credential_id}}, "the device page knows who they are")
  })

  test("the answer names the account recovered, whatever account the browser says the passkey is", async () => {
    const {browser, went, identifier, press} = await recovering()
    const {assert: asked} = browser
    browser.assert = async (options) => ({...(await asked(options)), identifier: "per_" + "1".repeat(64)})
    await press("make-passkey")
    assert.equal(answered(went[0]).identifier, identifier)
  })

  test("an account with no name is shown by its identifier", async () => {
    const {browser, identifier, text, press} = await recovering("sign_in", {prepare: (net) => net.handles.clear()})
    assert.equal(text("make-name"), identifier)
    await press("make-passkey")
    assert.equal(browser.calls[0].create.name, identifier)
  })

  test("a request past its time once the passkey is made says so and offers to start the sign-in again, where it came from", async () => {
    for (const [during, asked] of [["create", ["create"]], ["assert", ["create", "assert"]]]) {
      const {env, browser, went, request, shown, text, press, doc, net, identifier} = await recovering()
      const ceremony = browser[during]
      browser[during] = async (options) => {
        const made = await ceremony(options)
        env.clock.now = request.expires_at
        return made
      }
      await press("make-passkey")
      assert.equal(net.logs.get(identifier).length, 3, "the passkey is added all the same")
      assert.deepEqual(went, [], during)
      assert.deepEqual([shown(), text("late-says")], [["added-late"], "The sign-in timed out. Start it again with your new passkey:"], "no button for a request that takes no answer")
      assert.equal(doc.getElementById("start-again").hidden, false)
      assert.equal(doc.getElementById("start-again").href, request.return)
      assert.deepEqual(ceremonies(browser), asked)
    }
  })

  test("a request that runs out while somebody only looks is said to have, before the passkey is added and after it, and one is added all the same", async (t) => {
    t.mock.timers.enable({apis: ["setTimeout"]})
    const says = {
      sign_in: ["The sign-in timed out. You can still add a passkey here, then go back and sign in again.", "The sign-in timed out. Start it again with your new passkey:", "Start again at https://alice.example"],
      confirm: ["This request timed out. You can still add a passkey here, then go back and try again.", "This request timed out. Go back and try again:", "Go back to https://alice.example"]
    }
    for (const [name, [before, after, leads]] of Object.entries(says)) {
      const {env, went, request, shown, text, press, doc, net, identifier} = await recovering(name)
      const at = (id) => doc.getElementById(id)
      const ends = () => {
        env.clock.now = request.expires_at
        t.mock.timers.tick(60_000)
      }
      const back = () => [at("start-again").hidden, text("start-again"), at("start-again").href, at("start-again").className]
      assert.deepEqual([shown(), at("over-note").hidden], [["make"], true])
      ends()
      assert.deepEqual([shown(), text("over-note"), at("make-for").hidden, at("have-way").hidden, back()], [["make"], before, true, true, [false, leads, request.return, "button"]], name)
      await press("make-passkey")
      assert.deepEqual([shown(), at("over-note").hidden, text("late-says"), back(), went], [["added-late"], true, after, [false, leads, request.return, "button primary"], []], name)
      assert.equal(net.logs.get(identifier).length, 3, "the passkey is added")
    }
    // A change waits for its person once the passkey is added; a prompt that is open then gives nothing.
    const {env, browser, went, request, shown, text, press} = await recovering("confirm")
    await press("make-passkey")
    assert.deepEqual(shown(), ["added"])
    let refuses
    browser.assert = () => new Promise((_gives, no) => (refuses = no))
    const pressed = press("continue")
    await until(() => refuses)
    env.clock.now = request.expires_at
    t.mock.timers.tick(60_000)
    refuses(Object.assign(new Error("closed"), {name: "NotAllowedError"}))
    await pressed
    assert.deepEqual([shown(), text("return-error"), went], [["added-late"], "", []])
  })

  test("a device added in another tab, before the passkey is asked for or while its prompt waits, is under it: one passkey, and back", async () => {
    for (const when of ["before", "during"]) {
      const {browser, env, went, net, identifier, press, passkey} = await recovering()
      const elsewhere = () => withDevice({...env, passkeys: passkey})
      const {create} = browser
      if (when === "before") await elsewhere()
      else browser.create = async (options) => (await elsewhere(), create(options))
      await press("make-passkey")
      assert.equal(went.length, 1, when)
      assert.deepEqual(ceremonies(browser), ["create", "assert"], when)
      assert.deepEqual(net.logs.get(identifier).slice(2).map(({key}) => key.kid), [identity.keys.device_1.kid, identity.keys.passkey_2.kid], when)
    }
  })

  test("a passkey made and then refused its place on the account is said so, and the next press adds one and goes back", async () => {
    const {browser, env, went, shown, text, press, passkey} = await recovering()
    const {fetch} = env
    env.wire.before = () => withDevice({...env, passkeys: passkey, fetch})
    await press("make-passkey")
    assert.equal(
      text("make-error"),
      "A new passkey was made on your device but was not added to your account, so it signs in nowhere. Press Add a passkey to try again."
    )
    assert.equal(text("make-passkey"), "Add a passkey")
    assert.deepEqual([shown(), went], [["make"], []])
    await press("make-passkey")
    assert.equal(went.length, 1)
    assert.deepEqual(ceremonies(browser), ["create", "create", "assert"])
  })

  test("a passkey whose landing was not read is found on the next press, with no second one made, and goes back", async () => {
    const {browser, env, went, shown, text, press} = await recovering("sign_in", {wrap: failingReadAfterWrite})
    await press("make-passkey")
    assert.match(text("make-error"), /could not be reached/)
    assert.deepEqual(shown(), ["make"])
    await press("make-passkey")
    assert.deepEqual(ceremonies(browser), ["create", "assert"])
    assert.equal(env.wire.posts.length, 1)
    assert.equal(went.length, 1)
  })

  test("the new passkey refused once is asked again by the button that opens the CYFR", async () => {
    const {browser, went, shown, text, press} = await recovering()
    const {assert: asked} = browser
    browser.assert = async () => {
      throw Object.assign(new Error("not allowed"), {name: "NotAllowedError"})
    }
    await press("make-passkey")
    assert.deepEqual([shown(), went], [["added"], []])
    assert.match(text("return-error"), /passkey was not used/)
    browser.assert = asked
    await press("continue")
    assert.equal(went.length, 1)
    assert.deepEqual(ceremonies(browser), ["create", "assert"])
  })

  test("opened by itself it stays the account's own page, and says when a passkey was added", async () => {
    const net = world()
    const {env, code, identifier} = await accountWithPasskey(net)
    const second = await authenticator(identity.keys.passkey_2, identifier, APPLE)
    const doc = documentFor("recover")
    await recoveryRun(doc, {...env, passkeys: second})
    doc.getElementById("code-input").value = code
    await doc.getElementById("enter-code").click()
    assert.equal(doc.getElementById("account").hidden, false)
    assert.equal(doc.getElementById("added-note").hidden, true)
    await doc.getElementById("add-passkey").click()
    assert.match(doc.getElementById("added-note").textContent, /^Your passkey is added\./)
    assert.equal(doc.getElementById("added-note").hidden, false)
    const rows = doc.getElementById("keys").children.map((row) => row.children[0].textContent)
    assert.match(rows[0], /^Passkey, added \S/)
    assert.match(rows[1], /^Apple Passwords passkey, added \S/)
  })
})

test("a request past its time leads back to the CYFR that sent it, on each page that signs one: a sign-in starts again there", async () => {
  const env = {...environment(null, world()), navigate: () => assert.fail("navigated")}
  for (const [page, run, carried] of [["sign", run_sign, (text) => text], ["recover", recoveryRun, (text) => `request=${text}`]]) {
    for (const [name, leads] of [["sign_in", "Start again at"], ["confirm", "Go back to"]]) {
      const {request} = signIn.requests[name]
      const doc = documentFor(page)
      await run(doc, {...env, now: () => request.expires_at, location: {hash: `#${carried(signIn.fragments.requests[name])}`}})
      assert.equal(doc.getElementById("refused").hidden, false, page)
      assert.equal(doc.getElementById("refused-text").textContent, "This request has expired.")
      assert.equal(doc.getElementById("start-again").hidden, false, `${page} ${name}`)
      assert.equal(doc.getElementById("start-again").href, request.return)
      assert.equal(doc.getElementById("start-again").textContent, `${leads} https://alice.example`, "where it goes is said")
    }
  }
})

describe("ways on", () => {
  const refused = () => Object.assign(new Error("The operation either timed out or was not allowed."), {name: "NotAllowedError"})

  test("the sign page offers a new person an @name and everybody their recovery code from the start, both carrying the request, and both stay once a passkey was refused", async () => {
    const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
    const text = signIn.fragments.requests.sign_in
    const doc = documentFor("sign")
    const fails = [refused(), Object.assign(new Error("aborted"), {name: "AbortError"}), new Unreachable()]
    await run_sign(doc, {...environment({assert: async () => { throw fails.shift() }}, world()), location: {hash: `#${text}`}, now: () => now, navigate: () => assert.fail("navigated")})
    const ways = () => ["new-link", "recover-link"].map((id) => doc.getElementById(id).href).concat(doc.getElementById("new-way").hidden)
    const said = () => doc.getElementById("ask-error").textContent
    assert.deepEqual(ways(), [`new#request=${text}`, `recover#request=${text}`, false])
    for (const sentence of [NONE_YET, NONE_YET, "could not be reached"]) {
      await doc.getElementById("use-passkey").click()
      assert.ok(said().includes(sentence), said())
      assert.deepEqual(ways(), [`new#request=${text}`, `recover#request=${text}`, false])
    }
  })

  test("a prompt left waiting past the request's time sends nothing, says so and offers to start again", async () => {
    const {request} = signIn.requests.sign_in
    const net = world()
    const {identifier} = await accountWithPasskey(net)
    const held = await authenticator(identity.keys.passkey_1, identifier)
    const doc = documentFor("sign")
    const env = {...environment(null, net), location: {hash: `#${fragment(request)}`}, navigate: () => assert.fail("navigated")}
    env.clock.now = request.expires_at - 1
    env.passkeys = {
      async assert(options) {
        const made = await held.assert(options)
        env.clock.now = request.expires_at
        return made
      }
    }
    await run_sign(doc, env)
    await doc.getElementById("use-passkey").click()
    assert.deepEqual([doc.getElementById("ask").hidden, doc.getElementById("refused-text").textContent], [true, "This request has expired."], "nothing is left to press")
    assert.equal(doc.getElementById("start-again").hidden, false)
    assert.equal(doc.getElementById("start-again").textContent, "Start again at https://alice.example")
  })

  test("offers no @name for a confirmation, refused or not", async () => {
    const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
    const net = world()
    await accountWithPasskey(net)
    const doc = documentFor("sign")
    const refusing = {assert: async () => { throw refused() }}
    const {request} = changes.cases.find((c) => !c.refused)
    await run_sign(doc, {...environment(refusing, net), now: () => request.expires_at - 1, location: {hash: `#${fragment(request)}`}, navigate: () => assert.fail("navigated")})
    const both = ["new-way", "have-title"].map((id) => doc.getElementById(id))
    assert.deepEqual([both.map(({hidden}) => hidden), doc.getElementById("ways").hidden], [[true, true], false], "the passkey alone is asked for")
    await doc.getElementById("use-passkey").click()
    assert.equal(doc.getElementById("ask-error").textContent, NONE_PICKED)
    assert.equal(doc.getElementById("new-way").hidden, true)
  })

  test("every page says that it opens before its script has anything to show, and that alone", () => {
    for (const page of ["new", "sign", "device", "recover", "devices", "publishing"]) {
      const doc = documentFor(page)
      assert.deepEqual(doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id), ["opening"], page)
      assert.match(readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8"), /<main>\n<section id="opening">\n<p>Opening…<\/p>\n<\/section>/, page)
    }
  })

  test("every page whose configuration never comes, or comes in part, says that it opens, and what is wrong in time", async (t) => {
    const now = signIn.verify.find((c) => c.name === "a passkey signs in").now_ms
    const pages = {
      device: [deviceRun, `#${asks(identity.keys.device_1)}`],
      recover: [recoveryRun, "#"],
      devices: [devicesRun, "#"],
      publishing: [publishingRun, "#"],
      new: [createdRun, "#"]
    }
    const never = new Promise(() => {})
    const stalls = {"no answer": () => never, "half an answer": async () => ({status: 200, text: () => never})}
    for (const [page, [run, hash]] of Object.entries(pages)) {
      for (const [how, stalled] of Object.entries(stalls)) {
        t.mock.timers.enable({apis: ["setTimeout"]})
        const doc = documentFor(page)
        const shown = () => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
        let signal
        const env = {...environment(null, world()), now: () => now, location: {hash}, storage: null}
        const ended = run(doc, {...env, fetch: (_url, init) => ((signal = init.signal), stalled())})
        // A page reads its address first, which takes the engine's own time.
        while (!signal) await settled()
        await settled()
        t.mock.timers.tick(ANSWER_MS - 1)
        await settled()
        assert.deepEqual(shown(), ["opening"], `${page}, ${how}: waits`)
        t.mock.timers.tick(1)
        await ended
        assert.deepEqual(shown(), ["refused"], `${page}, ${how}`)
        assert.match(doc.getElementById("refused-text").textContent, /^CYFR could not be reached\./, `${page}, ${how}`)
        assert.equal(signal.aborted, true, `${page}, ${how}: the request ends too`)
        t.mock.timers.reset()
      }
    }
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
    assert.deepEqual(row.children.map((child) => child.textContent), [label.textContent, `Remove ${label.textContent}? It stops working at every CYFR, usually within five minutes. So does every browser it signed in and every device it let in. In a browser of your own, sign in again. On a device of your own, confirm with a passkey again in the CYFR app.`, "Remove", "Keep"])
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
    assert.equal(words(error), "That took too long. Try again.")
    const refusing = {get: async () => { throw refused() }}
    const cancelled = await passkeys(refusing, RP_ID, {limit: 5, timers}).assert({challenge: new Uint8Array(32)}).catch((e) => e)
    assert.equal(cancelled.name, "NotAllowedError")
  })

  // A browser that holds `held`, another account's passkey, and makes one of
  // its own, `made`: asked for any, it gives the other's, as a person may who
  // picks from two; asked for one, that one.
  async function holdingTwo() {
    const [held, made] = [await authenticator(identity.keys.passkey_2, `per_${"b".repeat(64)}`), await authenticator(identity.keys.passkey_1, null)]
    const allowed = []
    return {
      allowed,
      create: made.create.bind(made),
      assert: (options) => {
        allowed.push(options.allow?.map(b64))
        return (options.allow ? made : held).assert(options)
      }
    }
  }

  // The new page opened as the sign page's link opens it, for the sign-in's
  // request, and an account made there in a browser that holds another's,
  // `meanwhile()` called while its code is on screen: the section it ends on.
  const {request: asked} = signIn.requests.sign_in
  async function named(now, meanwhile = () => {}) {
    const sign = documentFor("sign")
    await run_sign(sign, {...environment(null, world()), location: {hash: `#${signIn.fragments.requests.sign_in}`}, now: () => asked.expires_at - 1})
    const [page, hash] = sign.getElementById("new-link").href.split("#")
    const doc = documentFor(page)
    const went = []
    const addresses = []
    const passkey = await holdingTwo()
    const net = world({policy: null})
    const env = {...environment(passkey, net, {now}), location: {hash: `#${hash}`}, navigate: (url) => went.push(url), readdress: (address) => addresses.push(address)}
    await createdRun(doc, env)
    doc.getElementById("name").value = "alice"
    doc.getElementById("name").handlers.input()
    await doc.getElementById("create").click()
    meanwhile(env)
    assert.deepEqual(addresses, [], "until the name is there, the address is the one that makes it")
    await doc.getElementById("saved").click()
    await settled()
    return {doc, env, net, passkey, went, addresses, shown: doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)}
  }

  test("someone with no @name gets one from the sign page and is taken on to the CYFR that asked", async () => {
    const {doc, net, passkey, went, shown} = await named(asked.expires_at - 60_000)
    assert.deepEqual(shown, ["done-return"])
    // Whoever wrote the link here, it says who asks and gets the answer before anything is pressed.
    assert.deepEqual(drawn(doc, "return-what"), {what: "Sign in to https://alice.example", facts: []})
    assert.equal(doc.getElementById("return-what-by").textContent, "Asked by https://alice.example, where your answer goes. Close this page if you did not expect that.")
    assert.equal(doc.getElementById("continue").textContent, "Open https://alice.example")
    await doc.getElementById("continue").click()
    assert.equal(went.length, 1)
    const [to, answered] = went[0].split("#")
    const {challenge, identifier} = parseFragment(answered)
    assert.deepEqual([to, challenge], [asked.return, asked.challenge])
    // The browser holds two accounts: the one just made signs in, and the other is not asked for.
    assert.deepEqual([passkey.allowed, identifier], [[[identity.keys.passkey_1.credential_id]], net.handles.get("alice")])
  })

  test("an account taken up again in another tab signs in as itself too, whatever else the browser holds", async () => {
    const passkey = await holdingTwo()
    const net = world({policy: null})
    const env = environment(passkey, net, {now: asked.expires_at - 60_000})
    const creation = await Creation.open(env)
    const code = await creation.begin("alice")
    creation.savedCode()
    const doc = documentFor("new")
    const went = []
    await createdRun(doc, {...env, location: {hash: `#request=${signIn.fragments.requests.sign_in}`}, navigate: (url) => went.push(url)})
    assert.equal(doc.getElementById("resume").hidden, false)
    doc.getElementById("resume-code").value = code
    await doc.getElementById("resume-continue").click()
    assert.equal(doc.getElementById("done-return").hidden, false)
    await doc.getElementById("continue").click()
    assert.deepEqual([passkey.allowed, parseFragment(went[0].split("#")[1]).identifier], [[[identity.keys.passkey_1.credential_id]], net.handles.get("alice")])
  })

  test("a request that ends before the @name is there stops nothing, and the way back to its CYFR is a link", async () => {
    const late = [
      await named(asked.expires_at - 60_000, (env) => (env.clock.now = asked.expires_at)),
      await named(asked.expires_at + 1)
    ]
    for (const {doc, went, shown} of late) {
      assert.deepEqual([shown, went], [["done-late"], []])
      const back = doc.getElementById("start-again")
      assert.deepEqual([back.hidden, back.textContent, back.href], [false, "Start again at https://alice.example", asked.return], "it says where it goes")
    }
  })

  test("once the @name is there, the page's address opens the making of one no more", async () => {
    for (const {addresses} of [await named(asked.expires_at - 60_000), await named(asked.expires_at + 1)]) {
      assert.deepEqual(addresses, [`sign#${signIn.fragments.requests.sign_in}`], "it is where the new passkey signs in")
    }
    const {env, passkey} = await accountWithPasskey(world({policy: null}))
    const doc = documentFor("new")
    const addresses = []
    await createdRun(doc, {...env, passkeys: passkey, readdress: (address) => addresses.push(address)})
    doc.getElementById("name").value = "bob"
    doc.getElementById("name").handlers.input()
    await doc.getElementById("create").click()
    await doc.getElementById("saved").click()
    assert.deepEqual([doc.getElementById("done").hidden, addresses], [false, ["devices"]], "one who came by themselves is at their passkeys")
    assert.match(doc.getElementById("done-name").textContent, /^@bob \(…[0-9a-f]{8}\)$/)
    assert.equal(doc.getElementById("done-name").textContent, `@bob (${doc.getElementById("done-tail").textContent})`, "what stands behind the name is explained")
  })

  test("whoever signs in to the app and is new gets an @name on the way, and the browser goes back to the device page with the request", async () => {
    const text = asks(identity.keys.device_1)
    const doc = documentFor("new")
    const went = []
    const net = world({policy: null})
    const storage = memoryStorage()
    await createdRun(doc, {...environment(await authenticator(identity.keys.passkey_1, null), net, {storage}), location: {hash: `#device=${text}`}, navigate: (url) => went.push(url)})
    doc.getElementById("name").value = "alice"
    doc.getElementById("name").handlers.input()
    await doc.getElementById("create").click()
    assert.deepEqual([went, storage.length], [[], 0])
    await doc.getElementById("saved").click()
    assert.deepEqual([went, net.handles.has("alice")], [[`device#${text}`], true])
    assert.deepEqual(remembered(storage).account(), {identifier: net.handles.get("alice"), key: {credential_id: identity.keys.passkey_1.credential_id}}, "the device page knows who they are")
  })

  test("whoever took longer over their @name than the app waits has the @name, and is led back to the app to begin again", async () => {
    const doc = documentFor("new")
    const [went, addresses] = [[], []]
    const net = world({policy: null})
    const env = environment(await authenticator(identity.keys.passkey_1, null), net)
    const hash = `#device=${asks(identity.keys.device_1)}`
    await createdRun(doc, {...env, location: {hash}, navigate: (url) => went.push(url), readdress: (address) => addresses.push(address)})
    doc.getElementById("name").value = "alice"
    doc.getElementById("name").handlers.input()
    await doc.getElementById("create").click()
    env.clock.now = 1790000600000
    await doc.getElementById("saved").click()
    const [again, late] = [doc.getElementById("start-again"), doc.getElementById("done-late")]
    assert.deepEqual([went, net.handles.has("alice"), late.hidden, addresses], [[], true, false, ["devices"]])
    assert.deepEqual([again.hidden, again.textContent, again.href], [false, "Return to the CYFR app", `${nativeSignIn.scheme}:/account/none?attempt=${ATTEMPT}`])
    // The recovery page asks for no code for an app that waits no more.
    const recover = documentFor("recover")
    await recoveryRun(recover, {...env, location: {hash}})
    assert.deepEqual([recover.getElementById("refused").hidden, recover.getElementById("refused-text").textContent, recover.getElementById("start-again").hidden], [false, "This sign-in timed out. Start it again in the CYFR app.", false])
  })

  test("the device page offers a new person an @name and everybody their recovery code, both carrying the app's request, which each refuses where it does not read", async () => {
    const text = asks(identity.keys.device_1)
    const doc = documentFor("device")
    await deviceRun(doc, {...environment(null, world()), location: {hash: `#${text}`}})
    assert.deepEqual(["new-link", "recover-link"].map((id) => doc.getElementById(id).href), [`new#device=${text}`, `recover#device=${text}`])
    for (const [page, run] of [["new", createdRun], ["recover", recoveryRun]]) {
      for (const bad of ["", asks(identity.keys.device_1, {code: "0000000000000000"})]) {
        const other = documentFor(page)
        await run(other, {...environment(null, world()), location: {hash: `#device=${bad}`}})
        assert.equal(other.getElementById("refused").hidden, false, page)
      }
    }
  })

  test("a change to sign gets nobody an @name: the new page refuses its request", async () => {
    const doc = documentFor("new")
    await createdRun(doc, {...environment(null, world()), location: {hash: `#request=${signIn.fragments.requests.confirm}`}})
    assert.deepEqual([doc.getElementById("refused").hidden, doc.getElementById("refused-text").textContent], [false, "This link does not work here."])
  })

  test("going back to the CYFR takes the page's place in the tab: Back never opens a request already answered", async () => {
    const {answer} = signIn.answers.passkey_sign_in
    const doc = Object.assign(documentFor("sign"), {body: {dataset: {page: "sign"}, hidden: false}})
    const went = []
    const other = () => assert.fail("another entry in the tab's history")
    const location = {origin: ORIGIN, hostname: RP_ID, hash: `#${signIn.fragments.requests.sign_in}`, assign: other, reload: other, replace: (url) => went.push(url)}
    const bytes = (text) => unb64(text, 1, 16384)
    const credentials = {
      get: async () => ({
        rawId: bytes(answer.credential_id),
        response: {userHandle: userId(answer.identifier), authenticatorData: bytes(answer.authenticator_data), clientDataJSON: bytes(answer.client_data), signature: bytes(answer.signature)}
      })
    }
    const own = Object.getOwnPropertyDescriptor(globalThis, "navigator")
    const {now} = Date
    Object.defineProperty(globalThis, "navigator", {configurable: true, value: {credentials}})
    globalThis.document = doc
    globalThis.window = {location, localStorage: memoryStorage(), addEventListener: () => {}, setTimeout: () => {}}
    Date.now = () => asked.expires_at - 1
    try {
      await import("../src/main.js?sign")
      await settled()
      await doc.getElementById("use-passkey").click()
      assert.deepEqual(went, [`${asked.return}#${signIn.fragments.answers.passkey_sign_in}`])

      // A link that goes on takes its place too, but where it opens another tab; any other link is the browser's.
      const click = (marked, held = {}) => {
        let left = true
        const link = {href: "https://alice.example/on"}
        doc.heard.click({...held, target: {closest: (of) => (marked && of === "a[data-in-place]" ? link : null)}, preventDefault: () => (left = false)})
        return left
      }
      assert.deepEqual([click(true), went.pop()], [false, "https://alice.example/on"])
      assert.deepEqual([click(false), click(true, {ctrlKey: true}), click(true, {metaKey: true}), went.length], [true, true, true, 1])
    } finally {
      Date.now = now
      delete globalThis.window
      delete globalThis.document
      Object.defineProperty(globalThis, "navigator", own)
    }
  })

  test("every link that goes on with a CYFR's request, or back to it, takes the page's place", () => {
    const inPlace = (page) =>
      [...readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8").matchAll(/<a [^>]*\bdata-in-place\b[^>]*>/g)].map(([tag]) => tag.match(/id="([^"]+)"/)[1])
    assert.deepEqual(["sign", "new", "recover"].map(inPlace), [["new-link", "recover-link", "start-again"], ["start-again"], ["have-link", "start-again"]])
  })

  test("where a recovery code is shown it is said what it opens and where to keep it, and as it is made first that nobody can give another", () => {
    const shown = (page) => readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8").match(/<section id="show-code"[\s\S]*?<p class="code"/)[0]
    assert.ok(shown("new").includes("Anyone who has it can open your account, so keep it apart from this computer, at home for example. If you lose it, nobody can give you another.</p>"))
    assert.ok(shown("recover").includes("Anyone who has it can open your account, so keep it apart from this computer, at home for example.</p>"))
  })

  test("the finished and recovery-code pages link on, and promise no code that cannot be had", () => {
    const html = (page) => readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8")
    assert.match(html("new").match(/<section id="done"[\s\S]*?<\/section>/)[0], /<a href="devices">/)
    for (const page of ["new", "recover"]) assert.doesNotMatch(html(page), /nobody can make you another/i)
  })

  test("the new page asks what to call the person, the field read by that question, and asks nobody to make an account", () => {
    const page = readFileSync(new URL("../src/new.html", import.meta.url), "utf8")
    assert.match(page, /<title>Get your @name<\/title>/)
    const choose = page.match(/<section id="choose" hidden>[\s\S]*?<\/section>/)[0]
    assert.match(choose, /<h1 id="name-title">What should we call you\?<\/h1>/)
    assert.match(choose, /<span>@<\/span><input id="name" type="text" aria-labelledby="name-title"/)
    assert.match(choose, /One name for every CYFR, and nobody else gets it\./)
    assert.match(choose, /id="create">That's me<\/button>/)
    assert.match(page.match(/<section id="resume" hidden>[\s\S]*?<\/section>/)[0], /<h1>Finish getting your @name<\/h1>/)
    assert.doesNotMatch(page, /\b(?:creat(?:e|ing)|mak(?:e|ing)) (?:an|your|the) account|\bhandles?\b/i)
  })

  // A passkey the browser holds may be on no account, and then no page is
  // refused it by the browser: the recovery code waits for no refusal.
  // At a library's computer the code is the last thing to type: it opens the
  // account for whoever has it then, and a passkey is made on that computer.
  test("each page that asks a passkey says under its button, from the start, how a phone's may be used, and where alone the recovery code is typed", () => {
    for (const page of ["sign", "devices", "device", "publishing"]) {
      const ask = readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8").match(/<section id="ask" hidden>([\s\S]*?)<\/section>/)[1]
      assert.equal(ask.match(/recovery code/g).length, 1, page)
      const at = ask.search(/<p[^>]*>Is your passkey on your phone or tablet\? Press <strong>Use your passkey<\/strong> and choose it, if your browser offers that\. Scan the QR code; both devices need Bluetooth on\.<\/p>\n<p[^>]*>No passkey you can use here\? <a href="recover"[^>]*>Use your recovery code<\/a>, only on your own computer or phone — never type it on someone else's\.<\/p>/)
      assert.ok(at > 0, page)
      const before = ask.slice(0, at)
      assert.match(before, /class="primary(?: wide)?"/, page)
      assert.equal((before.match(/<div\b/g) ?? []).length, (before.match(/<\/div>/g) ?? []).length, `${page}: in no block of its own`)
    }
  })

  // A CYFR asks an account's log again at least this often (Freshness).
  test("the recovery page says what the code does before it is typed, and what replacing everything ends", () => {
    const read = readFileSync(new URL("../src/recover.html", import.meta.url), "utf8")
    const section = (id) => read.match(new RegExp(`<section id="${id}"[\\s\\S]*?</section>`))[0]
    assert.ok(section("enter").indexOf("Type it only on your own computer or phone. If this one isn't yours, use a passkey or wait until you're on your own device.</p>") < section("enter").indexOf("<textarea"), "before the code is typed")
    assert.match(section("enter"), /Type it only on[^]*With it you can add a passkey or remove one you lost, and it keeps working\. Replace everything ends it, with every passkey, device and publishing key\. If you lose the code and every passkey, nobody can bring your account back\./)
    assert.match(section("account"), /This ends every passkey, device, recovery code and publishing key of your account\./)
  })

  test("a passkey added with the recovery code ends with the code said to work still, on the account's own page and on the way to a CYFR", async () => {
    const back = await recovering("confirm")
    await back.press("make-passkey")
    assert.deepEqual(back.shown(), ["added"])
    assert.match(readFileSync(new URL("../src/recover.html", import.meta.url), "utf8").match(/<section id="added"[\s\S]*?<\/section>/)[0], /Your recovery code still works\./)
    const net = world()
    const account = await accountWithPasskey(net)
    const doc = documentFor("recover")
    await recoveryRun(doc, {...account.env, passkeys: await authenticator(identity.keys.passkey_2, account.identifier)})
    doc.getElementById("code-input").value = account.code
    await doc.getElementById("enter-code").click()
    assert.equal(doc.getElementById("added-note").hidden, true)
    await doc.getElementById("add-passkey").click()
    assert.equal(doc.getElementById("added-note").textContent, "Your passkey is added. Your recovery code still works.")
  })

  test("the publishing page says which key of a name never ends by itself", () => {
    assert.match(readFileSync(new URL("../src/publishing.html", import.meta.url), "utf8"), /unless it is the last one used or made for its name\./)
  })

  test("the question before a key is removed says how long it may last", () => {
    const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8")
    const bound = read("../../../crates/sanctum/src/people.rs").match(/POLL_MS: RangeInclusive<u64> = [\d_]+\.\.=(\d+) \* 60 \* 1_000;/)[1]
    assert.equal(Number(bound), 5, "the five minutes that the question names")
    assert.match(read("../src/view.js"), /It stops working at every CYFR, usually within five minutes\./)
  })

  test("a person who comes from a CYFR has a way with an @name and one without, alike and neither smaller", () => {
    const html = readFileSync(new URL("../src/sign.html", import.meta.url), "utf8")
    const [, ways] = html.match(/<div class="ways" id="ways">([\s\S]*?)\n<\/div>\n<\/div>\n/)
    assert.deepEqual([...ways.matchAll(/<h2[^>]*>([^<]+)</g)].map(([, title]) => title), ["I have an @name", "I am new to CYFR"])
    assert.deepEqual([...ways.matchAll(/class="(?:button )?primary" id="([^"]+)"/g)].map(([, id]) => id), ["use-passkey", "new-link"])
    assert.ok(ways.includes("<p>Your @name is your account for every CYFR. A passkey opens it: your fingerprint, face or PIN, no password.</p>\n<p>Get it first, then continue to this CYFR. Only members, or people with a setup link or invitation, can sign in.</p>"))
    assert.ok(html.indexOf(ways) < html.indexOf("No passkey you can use here?"))
    assert.ok(html.indexOf('id="ask-error"') < html.indexOf(ways), "what went wrong is said where both ways are in sight")
  })

  // Whatever keeps a person's passkeys gives a new one to each computer that is
  // signed in there, the lost one among them.
  test("whoever lost a computer finds what comes first, on every page before the key that adds a passkey, and one sentence each", () => {
    const warning = "<strong>If a computer of yours is lost or stolen</strong>, first sign it out of your Google or Apple account or password manager, or remove it there: a new passkey would reach it too."
    const before = (page, section, ...presses) => {
      const [, held] = readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8").match(new RegExp(`<section id="${section}" hidden>([\\s\\S]*?)</section>`))
      const at = held.indexOf(warning)
      assert.ok(at >= 0, `${page}: ${section}`)
      for (const id of presses) assert.ok(at < held.indexOf(`id="${id}"`), `${page}: before ${id}`)
    }
    before("recover", "make", "make-passkey")
    before("recover", "account", "add-passkey", "replace")
    before("devices", "list", "add-passkey")
  })

  // What a page offers has to be there: a passkey is added on the devices and
  // the recovery page, and a device's key where its app leads.
  test("no page sends anybody to an app or a box, but the one that the app opens, which leads back there", () => {
    const html = (page) => readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8")
    // That an app of theirs is signed out sends nobody to it.
    const ends = "Every browser and CYFR app of yours is signed out"
    // What the sign page shows where the app there asks that its computer is let in stands hidden till then.
    const lettingIn = /<p class="care" id="care" hidden>.*?<\/p>|<section id="(?:signed|handed|over)" hidden>.*?<\/section>|<button [^>]*id="return" hidden>.*?<\/button>|<p id="opens" hidden>.*?<\/p>/gs
    assert.equal(html("sign").match(lettingIn).length, 6)
    for (const page of ["new", "sign", "recover", "devices", "publishing"]) {
      const shown = html(page).replace(ends, "")
      assert.doesNotMatch(page === "sign" ? shown.replace(lettingIn, "") : shown, /\bapp\b|\bbox\b|approve/i, page)
    }
    assert.ok(html("devices").includes('It cannot remove itself. Add another, reload this page and use that one. Or use <a href="recover">your recovery code</a>.'), "nor to a device for what a passkey or the code alone does")
    assert.match(html("device").match(/<section id="signed" hidden>([\s\S]*?)<\/section>/)[1], /<h1>Return to the CYFR app<\/h1>\s*<p>Go back to the app\./)
    assert.match(html("device"), /<button type="button" class="primary wide" id="return" hidden>Return to the CYFR app<\/button>/)
  })

  test("the terms and the privacy policy are a link on every page, whatever it shows, in a tab of their own", () => {
    for (const page of ["new", "sign", "device", "recover", "devices", "publishing"]) {
      const after = readFileSync(new URL(`../src/${page}.html`, import.meta.url), "utf8").split("</main>")[1]
      const links = [...after.matchAll(/<a href="([^"]+)" target="_blank" rel="noopener noreferrer">([^<]+)<\/a>/g)].map(([, to, text]) => [to, text])
      assert.deepEqual(links, [["/legal/terms", "Terms"], ["/legal/privacy", "Privacy"]], page)
    }
  })
})

describe("a page with a new recovery code that nobody saved yet", () => {
  const code = (at) => at("code").children.map(({textContent = ""}) => textContent).join("")
  const shown = (doc) => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
  // A new account up to its code, and what the page has its browser do about its being left.
  async function standing() {
    const net = world({policy: null})
    const asks = []
    const heard = {}
    const env = {...environment(await authenticator(identity.keys.passkey_1, null), net), asksToLeave: (is) => asks.push(is), leaving: (does) => (heard.leaves = does), anewAfter: () => asks.push("anew")}
    const doc = documentFor("new")
    const at = (id) => doc.getElementById(id)
    await createdRun(doc, env)
    at("name").value = "alice"
    at("name").handlers.input()
    await at("create").click()
    assert.deepEqual(shown(doc), ["show-code"])
    return {net, env, doc, at, asks, leaves: () => heard.leaves()}
  }

  test("has its browser ask before it is left, until the code is saved, and never else", async () => {
    const {doc, at, asks, leaves} = await standing()
    assert.deepEqual(asks, [true])
    await at("saved").click()
    assert.deepEqual([shown(doc), asks], [["done"], [true, false]])
    leaves()
    assert.deepEqual(asks, [true, false], "nothing is given up that is done")
  })

  test("once it is left goes on with nothing and asks no more, also where the browser shows it again as it was", async () => {
    const {net, env, at, asks, leaves} = await standing()
    leaves()
    assert.deepEqual([at("code").children, asks], [[], [true, false, "anew"]], "nothing holds up that it is loaded anew")
    await at("saved").click()
    assert.deepEqual([net.logs.size, env.storage.length], [0, 0], "a code that nobody can see is saved by nobody")
  })

  test("whose code is typed elsewhere, where its account is not there, says where that is finished", async () => {
    const {env, at} = await standing()
    const doc = documentFor("recover")
    await recoveryRun(doc, env)
    doc.getElementById("code-input").value = code(at)
    await doc.getElementById("enter-code").click()
    assert.equal(doc.getElementById("enter-error").textContent, "No account was found for this recovery code. If you already pressed “I saved it” while getting your @name, go back to “Get your @name” in that browser to finish; otherwise start again.")
  })
})

// Two passkeys for one @name look alike where they are kept, and the account
// service may know nothing of an account that is there: so nobody is told to
// delete one, and no page does.
test("a passkey that opens no account is said to open none, on each page that looks, and the one on hand for the @name is the way on", async () => {
  const SAYS = "This passkey isn't linked to an account. Use another passkey or your recovery code, or start over with “Get your @name” if you didn't finish creating it."
  const pages = [["device", deviceRun, `#${asks(identity.keys.device_1)}`, "use-passkey"], ["devices", devicesRun, "", "open"], ["publishing", publishingRun, "", "open"]]
  const errorAt = async (fetch) => {
    const said = []
    for (const [page, run, hash, button] of pages) {
      const doc = documentFor(page)
      await run(doc, {...environment(await authenticator(identity.keys.passkey_1, `per_${"c".repeat(64)}`), {...world(), ...(fetch && {fetch})}), location: {hash}, navigate: () => assert.fail("navigated")})
      await doc.getElementById(button).click()
      said.push(doc.getElementById("ask-error").textContent)
    }
    return said
  }
  assert.deepEqual(await errorAt(), [SAYS, SAYS, SAYS])
  for (const said of ["view.js", ...["new", "sign", "device", "devices", "publishing", "recover"].map((page) => `${page}.html`)]) assert.doesNotMatch(readFileSync(new URL(`../src/${said}`, import.meta.url), "utf8"), /(?<!\.)\bdelete\b/i, said)
  // What stands between may answer with the same numbers.
  const {fetch} = world()
  for (const [status, text] of [[404, "<h1>Not found</h1>"], [404, ""], [404, '{"message":"no route"}'], [410, "<h1>Gone</h1>"]]) {
    const between = (url, init) => (url.includes("/directory/v1/") ? Promise.resolve({status, headers: new Headers(), text: async () => text}) : fetch(url, init))
    assert.deepEqual(await errorAt(between), Array(3).fill("Something went wrong. Try again."), `${status} ${text}`)
  }
})

describe("a request that runs out while somebody only looks", () => {
  const {request} = signIn.requests.sign_in
  const shown = (doc) => doc.querySelectorAll().filter((section) => !section.hidden).map(({id}) => id)
  const leads = (doc) => ["start-again"].map((id) => doc.getElementById(id)).map(({hidden, textContent, href}) => [hidden, textContent, href])[0]

  test("is said so by the sign page, which leads back to the CYFR, whatever was asked", async (t) => {
    t.mock.timers.enable({apis: ["setTimeout"]})
    for (const [name, begins] of [["sign_in", "Start again at"], ["confirm", "Go back to"]]) {
      const its = name === "confirm" ? changes.cases.find((c) => !c.refused).request : request
      const doc = documentFor("sign")
      const env = {...environment(null, world(), {now: its.expires_at - 1}), location: {hash: `#${fragment(its)}`}}
      await run_sign(doc, env)
      assert.deepEqual(shown(doc), ["ask"])
      env.clock.now++
      t.mock.timers.tick(1)
      assert.deepEqual([shown(doc), doc.getElementById("refused-text").textContent, leads(doc)], [["refused"], "This request has expired.", [false, `${begins} https://alice.example`, its.return]], name)
    }
  })

  test("is said so by the page of a new @name, which has it then, and leads back to the CYFR", async (t) => {
    const net = world({policy: null})
    const doc = documentFor("new")
    const went = []
    const env = {...environment(await authenticator(identity.keys.passkey_1, null), net, {now: request.expires_at - 1}), location: {hash: `#request=${signIn.fragments.requests.sign_in}`}, navigate: (url) => went.push(url)}
    t.mock.timers.enable({apis: ["setTimeout"]})
    await createdRun(doc, env)
    doc.getElementById("name").value = "alice"
    doc.getElementById("name").handlers.input()
    await doc.getElementById("create").click()
    await doc.getElementById("saved").click()
    assert.deepEqual(shown(doc), ["done-return"])
    // A prompt that is open as the time ends gives nothing and says nothing more.
    let refuses
    env.passkeys.assert = () => new Promise((_gives, no) => (refuses = no))
    const pressed = doc.getElementById("continue").click()
    await until(() => refuses)
    env.clock.now++
    t.mock.timers.tick(1)
    refuses(Object.assign(new Error("closed"), {name: "NotAllowedError"}))
    await pressed
    assert.deepEqual([shown(doc), went, doc.getElementById("return-error").textContent, leads(doc)], [["done-late"], [], "", [false, "Start again at https://alice.example", request.return]])
    assert.match(doc.getElementById("done-late-name").textContent, /^@alice /)
  })

  test("one that ends in many years is waited for, and not asked after without a stop", async () => {
    const far = {...request, expires_at: request.expires_at + 400 * 365 * DAY}
    const waits = []
    await run_sign(documentFor("sign"), {...environment(null, world()), location: {hash: `#${fragment(far)}`}, after: (ms) => waits.push(ms)})
    assert.deepEqual(waits, [2 ** 31 - 1], "the longest a browser's timer waits")
  })
})

test("a link whose request is none does not work, and nobody is told to try it again", async () => {
  const {request} = signIn.requests.sign_in
  const {return: _return, ...without} = request
  const wrong = {
    "another CYFR's way back": {...request, return: "https://evil.example/login"},
    "no way back": without,
    "a field more": {...request, more: 1},
    "another protocol": {...request, protocol: "cyfr-sign-in/v9"},
    "no purpose": {...request, purpose: "other"}
  }
  for (const [what, asked] of Object.entries(wrong)) {
    for (const [page, run, hash] of [["sign", run_sign, ""], ["new", createdRun, "request="], ["recover", recoveryRun, "request="]]) {
      const doc = documentFor(page)
      await run(doc, {...environment(null, world(), {now: request.expires_at - 1}), location: {hash: `#${hash}${fragment(asked)}`}})
      assert.deepEqual([doc.getElementById("refused").hidden, doc.getElementById("refused-text").textContent, doc.getElementById("start-again").hidden], [false, "This link does not work here.", true], `${page}: ${what}`)
    }
  }
})
