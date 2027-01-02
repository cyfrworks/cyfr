// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The registry's side of the account pages, held to
// contracts/vectors/registry_wire.json: the signed request that carries an
// operation (`cyfr-registry-request/v2`), the
// answer for one handle (`cyfr-handle/v1`) and the
// error envelope a refusal comes in. At an account's birth the page signs
// `policy.accept` and `handle.claim` with the recovery key; the publishing keys
// page signs `tokens.*` with the person's passkey, and reads their answers
// (`tokensAnswer`). No other page signs for the registry, and none signs a
// request that somebody else wrote.

import {Refusal, b64, check, fields, isHost, isIdentifier, isDirectoryUrl, isObject, jcs, utf8} from "./encoding.js"

export const PROTOCOL = "cyfr-registry-request/v2"
export const HANDLE_PROTOCOL = "cyfr-handle/v1"
export const MAX_BYTES = 16384
export const LIFETIME_MS = 120000

/** The route the registry takes each operation at. */
export const ROUTES = {
  "handle.claim": "/v1/namespaces/personal/claim",
  "policy.accept": "/v1/legal/accept",
  "tokens.mint": "/v1/tokens/mint",
  "tokens.list": "/v1/tokens/list",
  "tokens.revoke": "/v1/tokens/revoke"
}

const PERSONAL = /^[a-z0-9]+(-[a-z0-9]+)*$/
const PUBLISHER_LABEL = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/
const LABEL = /^[\x20-\x7E]{1,64}$/
const TOKEN_ID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/
const TOKEN = /^cyfr_pt_[a-z2-7]{52}$/
const TIME = /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/

const slug = (value) =>
  typeof value === "string" && value.includes(".") && value.length <= 253 && value.split(".").every((label) => PUBLISHER_LABEL.test(label))

/** Every refusal the registry writes: CYFR's name by the registry's code. */
export const REFUSALS = {
  REQUEST_MALFORMED: "request_malformed",
  WRONG_PROTOCOL: "wrong_protocol",
  WRONG_REGISTRY: "wrong_registry",
  UNKNOWN_OPERATION: "unknown_operation",
  REQUEST_EXPIRED: "expired",
  EXPIRY_TOO_FAR: "expiry_too_far",
  UNKNOWN_IDENTITY: "unknown_identity",
  DIRECTORY_UNAVAILABLE: "directory_unavailable",
  WRONG_DIRECTORY: "wrong_directory",
  BAD_SIGNATURE: "bad_signature",
  REPLAYED: "replayed",
  IDENTITY_BANNED: "banned",
  NOT_APPELLANT_OF_RECORD: "not_appellant",
  ACTION_NOT_FOUND: "action_not_found",
  APPEAL_TOO_EARLY: "appeal_too_early",
  NAMESPACE_UNOWNED: "namespace_unowned",
  SLUG_TAKEN: "handle_taken",
  ALREADY_CLAIMED: "has_other_handle",
  INVALID_USERNAME: "handle_invalid",
  RESERVED: "handle_reserved",
  NAMESPACE_RESERVED: "namespace_reserved",
  CLAIM_NOT_PENDING: "claim_not_pending",
  DNS_UNVERIFIED: "dns_unverified",
  DNS_TIMEOUT: "dns_timeout",
  POLICY_ACCEPTANCE_REQUIRED: "policy_required",
  RATE_LIMITED: "rate_limited",
  NOT_YOUR_NAMESPACE: "not_your_namespace",
  TOKEN_NOT_FOUND: "token_not_found",
  HANDLE_NOT_FOUND: "handle_not_found"
}

/** Whether `value` is a name a person can claim: 1 to 39 of `a-z`, `0-9` and single inner hyphens. */
export function isHandle(value) {
  return typeof value === "string" && value.length <= 39 && PERSONAL.test(value)
}

/** Whether `value` is a name a person can give a publishing key: 1 to 64 printable ASCII characters. */
export function isLabel(value) {
  return typeof value === "string" && LABEL.test(value)
}

/** A request to sign, unsigned, from its fields; `nonce` as its 16 bytes. */
export function compose({registry, operation, identifier, signer, nonce, now, body}) {
  return {
    protocol: PROTOCOL,
    registry,
    operation,
    identifier,
    signer,
    nonce: b64(nonce),
    expires_at: now + LIFETIME_MS,
    body
  }
}

/** The bytes a request's signer signs: its JCS form without `sig`. */
export function signingBytes(request) {
  const {sig: _sig, ...unsigned} = request
  return utf8(jcs(unsigned))
}

/**
 * A request signed by an Ed25519 key (`ed25519Key`): the bytes sent, its
 * JCS form with `sig`. Throws `request_malformed` past `MAX_BYTES`, as the
 * registry would refuse it.
 */
export async function signWith(request, key) {
  const signed = {...request, sig: b64(await key.sign(signingBytes(request)))}
  return sent(signed)
}

/** The bytes of a request carrying its signer's passkey assertion as `sig`, bounded as `signWith`'s. */
export function sent(signed) {
  const bytes = jcs(signed)
  if (utf8(bytes).length > MAX_BYTES) throw new Refusal("request_malformed")
  return bytes
}

/**
 * The refusal an error envelope names, or "malformed_answer": its first
 * error carries a code of the table and a string message, and it holds no
 * null.
 */
export function refusal(bytes) {
  const envelope = parse(bytes)
  const first = isObject(envelope) && Array.isArray(envelope.errors) ? envelope.errors[0] : null
  if (!isObject(first) || !Object.hasOwn(REFUSALS, first.code) || typeof first.message !== "string") return "malformed_answer"
  try {
    jcs(envelope)
  } catch (_error) {
    return "malformed_answer"
  }
  return REFUSALS[first.code]
}

/** Whether the answer `bytes`, one that something was done, is that `request` was: it says again which version is accepted, or which name whose account has. */
export function isDone(bytes, {operation, identifier, body}) {
  const answer = parse(bytes)
  const said = (name, value) => isObject(answer) && Object.hasOwn(answer, name) && answer[name] === value
  return Object.entries(body).every(([name, value]) => said(name, value)) && (operation !== "handle.claim" || said("identifier", identifier))
}

/**
 * Read the registry's answer for the one name `identifier` holds, asked of
 * `registry`: as `handleAnswer`, an answer for another account refused.
 */
export function nameAnswer(bytes, identifier, registry) {
  const found = handleAnswer(bytes, parse(bytes)?.handle, registry)
  return found.answer && found.answer.identifier !== identifier ? {error: "malformed_answer"} : found
}

/**
 * Read the registry's answer for `handle` asked of `registry` (its host):
 * `{answer: {registry, handle, identifier, directory}}`, or `{error}`, the
 * envelope's refusal or "malformed_answer".
 */
export function handleAnswer(bytes, handle, registry) {
  const answer = parse(bytes)
  if (isObject(answer) && Object.hasOwn(answer, "errors")) return {error: refusal(bytes)}
  try {
    if (!isObject(answer)) throw new Refusal("malformed_answer")
    fields(answer, ["protocol", "registry", "handle", "identifier", "directory"])
    const ok =
      answer.protocol === HANDLE_PROTOCOL &&
      answer.registry === registry &&
      answer.handle === handle &&
      isHost(registry) &&
      isHandle(handle) &&
      isIdentifier(answer.identifier) &&
      isDirectoryUrl(answer.directory)
    if (!ok) throw new Refusal("malformed_answer")
  } catch (error) {
    if (error instanceof Refusal) return {error: "malformed_answer"}
    throw error
  }
  const {protocol: _protocol, ...result} = answer
  return {answer: result}
}

// The members of each answer about tokens, and of a token in it.
const LISTED = ["id", "label", "namespace", "created_at"]
const isNamespace = (value) => isHandle(value) || slug(value)
const isId = (value) => typeof value === "string" && TOKEN_ID.test(value)
const listed = (token, more = {}) => {
  const {last_used_at: used, ...rest} = token
  fields(rest, [...LISTED, ...Object.keys(more)])
  const time = (value) => typeof value === "string" && TIME.test(value)
  check(token, "id", isId)
  check(token, "label", isLabel)
  check(token, "namespace", isNamespace)
  check(token, "created_at", time)
  if (used !== undefined) check(token, "last_used_at", time)
  for (const [key, valid] of Object.entries(more)) check(token, key, valid)
}
const TOKENS = {
  "tokens.mint": (answer) => listed(answer, {token: (value) => typeof value === "string" && TOKEN.test(value)}),
  "tokens.list": (answer) => {
    fields(answer, ["namespaces", "tokens"])
    for (const all of [check(answer, "namespaces", Array.isArray), check(answer, "tokens", Array.isArray)]) for (const one of all) if (!isObject(one)) throw new Refusal("malformed_answer")
    for (const {role, ...held} of answer.namespaces) {
      fields(held, ["namespace", "kind"])
      check(held, "namespace", held.kind === "personal" ? isHandle : slug)
      if (held.kind === "personal" ? role !== undefined : held.kind !== "publisher" || !["admin", "member"].includes(role)) throw new Refusal("malformed_answer")
    }
    for (const token of answer.tokens) listed(token)
  },
  "tokens.revoke": (answer) => {
    fields(answer, ["id"])
    check(answer, "id", isId)
  }
}

/**
 * Read the registry's answer to the signed `operation` about tokens:
 * `{answer}`, or `{error}`, the envelope's refusal or "malformed_answer".
 */
export function tokensAnswer(bytes, operation) {
  const answer = parse(bytes)
  if (isObject(answer) && Object.hasOwn(answer, "errors")) return {error: refusal(bytes)}
  try {
    if (!isObject(answer)) throw new Refusal("malformed_answer")
    jcs(answer)
    TOKENS[operation](answer)
  } catch (error) {
    if (error instanceof Refusal) return {error: "malformed_answer"}
    throw error
  }
  return {answer}
}

function parse(bytes) {
  try {
    return JSON.parse(bytes)
  } catch (_error) {
    return null
  }
}
