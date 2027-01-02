// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the pages ask of the network: the directory's one dynamic answer
// (`/account/config.json`), its log reads and signed writes
// (`cyfr-directory/v2`, contracts/vectors/directory_wire.json), and the
// registry's handle reads and signed operations. Nothing here carries a
// cookie, a referrer or a secret: every write is self-authenticating.
//
// A request with no answer (the network failed, the server answered 5xx, or
// nothing whole came in ANSWER_MS) is `Unreachable`: it may have landed. So
// is a directory write's answer that is neither its success nor its refusal (an unreadable 200,
// a page a proxy drew). The page that sent a write then sends the same
// bytes again, and the directory's `exists` is success; a registry claim
// is reconciled by reading its handle. Where a server did answer, with a 5xx,
// the connection is fine, and the page says so (`isAnswered`).
//
// One such answer is a refusal all the same, of a write that did not land: the
// directory's `capacity`. An account has so many changes in a day that a passkey
// signs (`writes`), which is a wait as any other, if mostly of hours, or the
// directory is full. A log that is full is a refusal as any other (`log_full`),
// of a passkey's change before it is of a recovery code's: what is left then
// still takes a passkey off.
//
// A server that has been asked too often says for how long to stop
// (`Retry-After`), and its refusal `rate_limited` carries that as `wait`, in
// seconds: undefined where the server does not say, or the browser withholds
// it, as from another origin, or it is longer than an attempt is kept.

import {isDirectoryUrl, isHome, isHost, isObject, jcs, refuse, utf8} from "./encoding.js"
import {LIFETIME_MS} from "./attempts.js"
import {hash, identifier as identifierOf, walk} from "./identity.js"
import {ROUTES, handleAnswer, isDone, nameAnswer, refusal, tokensAnswer} from "./registry.js"

/** What one account's log comes to at most (`limits`, directory_wire.json). */
export const LIMITS = {pages: 64, entries: 2000, bytes: 2097152, by_passkey: {entries: 1000, bytes: 1048576}}
/** Every refusal of a write that a directory answers with a 4xx, which says that the write did not land. */
const UNWRITTEN = ["not_found", "gone", "stale_head", "duplicate_key", "invalid", "unverified", "wrong_directory", "log_full", "rate_limited"]
/** How long an answer may take, whole: a page says nothing before its first one. */
export const ANSWER_MS = 15 * 1000

export class Unreachable extends Error {
  /** `isAnswered` where a server said that it cannot, with `status`, `said` being what it said, if that reads, and `wait` for how long. */
  constructor({isAnswered = false, status, said = null, wait} = {}) {
    super("unreachable")
    Object.assign(this, {isAnswered, status, said, wait})
  }
}

async function call(fetchFn, url, {method = "GET", body} = {}) {
  let response
  let text
  const controller = new AbortController()
  let timer
  const late = new Promise((_resolve, reject) => {
    timer = setTimeout(() => {
      controller.abort()
      reject(new Unreachable())
    }, ANSWER_MS)
  })
  const answer = async () => {
    response = await fetchFn(url, {
      method,
      body,
      headers: body ? {"content-type": "application/json"} : {},
      credentials: "omit",
      cache: "no-store",
      referrerPolicy: "no-referrer",
      signal: controller.signal
    })
    text = await response.text()
  }
  try {
    await Promise.race([answer(), late])
  } catch (_error) {
    throw new Unreachable()
  } finally {
    clearTimeout(timer)
  }
  let json
  try {
    json = JSON.parse(text)
  } catch (_error) {
    json = null
  }
  const said = response.headers.get("retry-after") ?? ""
  const wait = /^[1-9][0-9]*$/.test(said) && Number(said) * 1000 <= LIFETIME_MS ? Number(said) : undefined
  if (response.status >= 500) throw new Unreachable({isAnswered: true, status: response.status, said: json, wait})
  return {status: response.status, text, json, wait}
}

/** Throw the refusal `reason`, with the server's `wait` where it was asked too often. */
const refused = (reason, wait, detail = {}) => refuse(reason, reason === "rate_limited" ? {...detail, wait} : detail)

/**
 * The directory's configuration: its URL, the registry it names, and the
 * policy a first claim accepts, or null for a registry that asks for none.
 */
export async function readConfig(origin, fetchFn) {
  const {status, json} = await call(fetchFn, `${origin}/account/config.json`)
  const valid =
    status === 200 &&
    isObject(json) &&
    isDirectoryUrl(json.directory) &&
    isHome(json.registry) &&
    (json.policy === null || isPolicy(json.policy))
  if (!valid) refuse("bad_config")
  return {directory: json.directory, registry: json.registry, policy: json.policy}
}

function isPolicy(policy) {
  return (
    isObject(policy) &&
    typeof policy.version === "string" &&
    policy.version !== "" &&
    typeof policy.url === "string" &&
    /^https?:\/\//.test(policy.url)
  )
}

/**
 * The terms the policy's `url` serves, `{title, markdown}`: the registry
 * answers them as JSON (`{name, title, content_markdown}`) and this page
 * draws them. Any other answer is `bad_terms`.
 */
export async function readTerms(url, fetchFn) {
  const {status, json} = await call(fetchFn, url)
  const valid = status === 200 && isObject(json) && typeof json.title === "string" && json.title.trim() !== "" && typeof json.content_markdown === "string"
  if (!valid) refuse("bad_terms")
  return {title: json.title.trim(), markdown: json.content_markdown}
}

/** The directory at `url` (a directory URL), over `fetchFn`. */
export function directory(url, fetchFn) {
  const base = `${url}/directory/v1`

  async function write(path, account, entry) {
    const {status, json, wait} = await call(fetchFn, `${base}${path}`, {method: "POST", body: jcs(entry)}).catch((error) => {
      if (error.status !== 503 || error.said?.error !== "capacity") throw error
      return error.said.exhausted === "writes" ? refused("rate_limited", error.wait ?? Infinity) : refuse("full")
    })
    // An answer of another entry says nothing of this one.
    const isOurs = isObject(json) && json.identifier === account && json.seq === entry.seq && json.entry_hash === (await hash(entry))
    if (status === 200 && isOurs && ["created", "exists", "accepted"].includes(json.result)) return json
    // The directory refuses with a 4xx whose body names the refusal
    // (directory_wire.json); any other answer says nothing of whether the
    // write landed.
    if (status < 400 || !UNWRITTEN.includes(json?.error)) throw new Unreachable()
    const {error, ...detail} = json
    return refused(error === "log_full" && entry.signer.startsWith("recovery:") ? "log_ended" : error, wait, detail)
  }

  return {
    url,

    /**
     * The account's log read from its genesis, page by page, and walked:
     * `{state, entries}`. Throws `gone` for a tombstoned account,
     * `not_found` for one the directory does not hold, and the walk's refusal for
     * a log that does not verify or does not reach its head.
     */
    async read(identifier) {
      const entries = []
      let after = -1
      for (let pages = 0; pages < LIMITS.pages; pages++) {
        const {status, json, wait} = await call(fetchFn, `${base}/${identifier}?after=${after}`)
        // Anything between may answer so too: the account service alone says what it has.
        if (status === 410 && json?.error === "gone") refuse("gone")
        if (status === 404 && json?.error === "not_found") refuse("not_found")
        if (status === 429) refused("rate_limited", wait)
        if (status !== 200 || !isObject(json) || json.identifier !== identifier || json.from !== after + 1 || !Array.isArray(json.entries)) refuse("invalid_page")
        entries.push(...json.entries)
        if (entries.length > LIMITS.entries) refuse("invalid_page")
        if (json.next === null) {
          const {error, state} = await walk(entries)
          if (error) refuse("unverified", error)
          if (state.identifier !== identifier || state.head !== json.head || state.seq + 1 !== json.length) refuse("invalid_page")
          return {state, entries}
        }
        if (json.next !== after + json.entries.length || json.entries.length === 0) refuse("invalid_page")
        after = json.next
      }
      return refuse("invalid_page")
    },

    /** Register a genesis: resolves to the directory's answer, `created` or `exists`. */
    register: async (genesis) => write("/register", await identifierOf(genesis), genesis),

    /** Append one entry: resolves to `accepted` or `exists`; throws `stale_head`, `duplicate_key` and the rest. */
    append: (identifier, entry) => write(`/${identifier}/append`, identifier, entry)
  }
}

/** Refuse one more change of a log that has these `entries`, where there is none: by a passkey (`log_full`), or `byRecovery`, by the recovery code (`log_ended`). */
export function checkRoom(entries, byRecovery) {
  const most = byRecovery ? LIMITS : LIMITS.by_passkey
  const bytes = entries.reduce((sum, entry) => sum + utf8(jcs(entry)).length, 0)
  if (entries.length >= most.entries || bytes >= most.bytes) refuse(byRecovery ? "log_ended" : "log_full")
}

/** The registry at `origin` (whose host is `host`), over `fetchFn`. */
export function registry(origin, fetchFn) {
  const host = new URL(origin).hostname
  // What `read` finds in the answer to a read at `path`; one asked too often throws.
  const asked = async (path, read) => {
    const {text, wait} = await call(fetchFn, `${origin}${path}`)
    const found = read(text)
    return found.error === "rate_limited" ? refused(found.error, wait) : found
  }

  return {
    host,

    /** The host entries are published to and got from, which is not this one's: the registry says it in its discovery. Undefined where it does not say. */
    async publishes() {
      const {status, json} = await call(fetchFn, `${origin}/.well-known/cyfr-registry.json`).catch(() => ({}))
      return status === 200 && isObject(json) && isHost(json.registry) ? json.registry : undefined
    },

    /** Who holds `name`: `{answer}`, or `{error}` (`handle_not_found` for a free name). */
    handle: (name) => asked(`/v1/handles/${encodeURIComponent(name)}`, (text) => handleAnswer(text, name, host)),

    /** The name `identifier` holds: `{answer}`, or `{error}` (`handle_not_found` for an account with none). */
    nameOf: (identifier) => asked(`/v1/identities/${identifier}/handle`, (text) => nameAnswer(text, identifier, host)),

    /** Send a signed operation's bytes: resolves to the registry's answer, throws its refusal, or `Unreachable` for one that is of something else, which says nothing of this. */
    async send(operation, bytes) {
      const {status, text, json, wait} = await call(fetchFn, `${origin}${ROUTES[operation]}`, {method: "POST", body: bytes})
      if (status < 200 || status >= 300) return refused(refusal(text), wait)
      if (!isDone(text, JSON.parse(bytes))) throw new Unreachable({isAnswered: true})
      return json
    },

    /** Send the bytes of a signed `operation` about tokens: resolves to its answer, throws its refusal, or `Unreachable` for one that does not read, which may have been carried out. */
    async tokens(operation, bytes) {
      const {text, wait} = await call(fetchFn, `${origin}${ROUTES[operation]}`, {method: "POST", body: bytes})
      const found = tokensAnswer(text, operation)
      if (found.error === "malformed_answer") throw new Unreachable()
      return found.answer ?? refused(found.error, wait)
    }
  }
}
