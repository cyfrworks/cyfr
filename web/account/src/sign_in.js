// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The request a CYFR sends to /account/sign and the answer the page sends
// back, `cyfr-sign-in/v1`, in the browser, held to
// contracts/vectors/sign_in.json. The page reads the request out of its
// fragment, refuses one that is malformed or past its expiry, signs its
// digest with the passkey the person picks, and puts the answer in the
// fragment of the request's `return`. A browser holding no passkey of the
// account answers a sign-in with a new passkey instead (`newPasskey`),
// which a device of the account adds once the person compares its code.
// Checking the answer is the CYFR's.

import {fromB64url} from "./base64url.js"
import {Refusal, b64, binary, check, digestOf, directoryOrigin, fields, isDigest, isDirectoryUrl, isHome, isMs, isObject, jcs, protocol, refuse, sha256, utf8} from "./encoding.js"
import {readToSign} from "./registry.js"

export const PROTOCOL = "cyfr-sign-in/v1"
export const CHALLENGE_BYTES = 32
export const MAX_FRAGMENT_BYTES = 32768

const REQUIRED = ["protocol", "purpose", "audience", "challenge", "expires_at", "return"]
const BY_PURPOSE = {sign_in: [], confirm: ["subject"], registry: ["registry_request"]}
// What a confirm request may carry: the confirmation's record, whose
// digest is its subject, and its title.
const OPTIONAL = {sign_in: [], confirm: ["record", "title"], registry: []}
const MAX_TITLE_BYTES = 255

/**
 * Read a request from its JSON map in Prima's order (crates/prima/src/identity/sign_in.rs).
 * Resolves nothing: returns the map, or throws its `Refusal`.
 */
export function readRequest(map) {
  if (!isObject(map)) refuse("invalid_field", {field: "request"})
  protocol(map, PROTOCOL)
  if (!Object.hasOwn(map, "purpose")) refuse("missing_field", {field: "purpose"})
  if (!Object.hasOwn(BY_PURPOSE, map.purpose)) refuse("invalid_field", {field: "purpose"})
  fields(map, [...REQUIRED, ...BY_PURPOSE[map.purpose]], OPTIONAL[map.purpose])
  check(map, "audience", isHome)
  binary(map, "challenge", CHALLENGE_BYTES)
  check(map, "expires_at", isMs)
  check(map, "return", (value) => isDirectoryUrl(value) && directoryOrigin(value).origin === map.audience)
  if (Object.hasOwn(map, "subject")) check(map, "subject", isDigest)
  if (Object.hasOwn(map, "record")) check(map, "record", isObject)
  if (Object.hasOwn(map, "title")) check(map, "title", isTitle)
  else if (Object.hasOwn(map, "record")) refuse("missing_field", {field: "title"})
  if (Object.hasOwn(map, "registry_request")) {
    try {
      readToSign(map.registry_request)
    } catch (error) {
      if (error instanceof Refusal) refuse("invalid_field", {field: "registry_request"})
      throw error
    }
  }
  return map
}

const isTitle = (value) => isText(value) && utf8(value).length <= MAX_TITLE_BYTES

function isText(value) {
  return typeof value === "string" && value !== "" && ![...value].some((c) => c.charCodeAt(0) < 0x20 || c.charCodeAt(0) === 0x7f)
}

/**
 * The change a confirm request signs, in its own words, once the record it
 * carries is found to be the one it signs: `what`, its title and the
 * resource the record's preview names, when it names one ("Add the program
 * antigravity"); and `facts`, each `[label, lines]`.
 * Every value is the record's, which the request beside it can neither
 * change, add to nor hide. Resolves to null for a request that carries no
 * record, as a CYFR older than its carriage sends it; throws
 * `invalid_field` (record) for a record whose digest is not the request's
 * subject or whose resource or facts do not read, which nothing may sign.
 */
export async function named(request) {
  if (request.purpose !== "confirm" || !Object.hasOwn(request, "record")) return null
  if ((await digestOf(utf8(jcs(request.record)))) !== request.subject) refuse("invalid_field", {field: "record"})
  const {preview} = request.record
  const facts = isObject(preview) ? factsOf(preview) : null
  const named = isObject(preview) && Object.hasOwn(preview, "resource") ? [preview.resource] : []
  if (!facts || !named.every(isText)) refuse("invalid_field", {field: "record"})
  return {what: [request.title, ...named].join(" "), facts}
}

// A preview's facts (crates/prima/src/confirm.rs): where the change was asked
// (the athanor's name isolated, so no character of it reorders the address
// after it), then each detail by the labels the preview carries and in their order, or
// by its own name in a record stored without labels. Null for a preview
// whose labels are not one for each detail, or a value that is not text.
function factsOf({athanor, home, details = {}, labels}) {
  if (!isObject(details) || !isText(athanor) || !isText(home)) return null
  const names = Object.keys(details).sort()
  const pairs = labels === undefined ? names.map((name) => [name, name]) : labels
  if (!Array.isArray(pairs) || !pairs.every((pair) => Array.isArray(pair) && pair.length === 2 && pair.every(isText))) return null
  if (JSON.stringify(pairs.map(([name]) => name).sort()) !== JSON.stringify(names)) return null
  const facts = [["In", `\u2068${athanor}\u2069 at ${home}`], ...pairs.map(([name, label]) => [label, details[name]])].map(([label, value]) => [label, [value].flat()])
  return facts.every(([, lines]) => lines.every(isText)) ? facts : null
}

/**
 * The 32 bytes the passkey signs: SHA-256 of the request's JCS bytes for
 * `sign_in` and `confirm`, and of the registry request's with `signer`
 * set to the passkey's kid for `registry`.
 */
export function digest(request, signer) {
  if (request.purpose === "registry") return sha256(utf8(jcs({...request.registry_request, signer})))
  return sha256(utf8(jcs(request)))
}

/**
 * The page's answer from the assertion the passkey made: the request's
 * challenge, the identifier its user handle names, the credential's raw
 * id and the three signed byte fields, and the signer for `registry`.
 */
export function answer(request, {identifier, credentialId, authenticatorData, clientData, signature}, signer) {
  return {
    challenge: request.challenge,
    identifier,
    credential_id: b64(credentialId),
    authenticator_data: b64(authenticatorData),
    client_data: b64(clientData),
    signature: b64(signature),
    ...(request.purpose === "registry" ? {signer} : {})
  }
}

/**
 * The page's answer offering a new passkey for the account `identifier`
 * names: the request's challenge and the passkey's `key` as the account's
 * log would list it (`identity.js`'s `keyOf`). It signs nothing.
 */
export function newPasskey(request, identifier, key) {
  return {challenge: request.challenge, identifier, key}
}

/** The fragment that carries a request or an answer: unpadded base64url of its JCS bytes. */
export function fragment(object) {
  return b64(utf8(jcs(object)))
}

/**
 * The JSON object a fragment carries, its length checked before it is
 * decoded: throws `too_large` past `MAX_FRAGMENT_BYTES`, and
 * `invalid_fragment` for anything that is not unpadded base64url, in its
 * one spelling, of a JSON object's JCS bytes.
 */
export function parseFragment(text) {
  if (typeof text !== "string") refuse("invalid_fragment")
  if (text.length > MAX_FRAGMENT_BYTES || utf8(text).length > MAX_FRAGMENT_BYTES) refuse("too_large")
  try {
    const bytes = fromB64url(text)
    if (b64(bytes) !== text) refuse("invalid_fragment")
    const json = new TextDecoder("utf-8", {fatal: true}).decode(bytes)
    const object = JSON.parse(json)
    if (!isObject(object) || jcs(object) !== json) refuse("invalid_fragment")
    return object
  } catch (_error) {
    return refuse("invalid_fragment")
  }
}
