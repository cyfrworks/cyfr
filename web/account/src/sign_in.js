// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The request a CYFR sends to /account/sign and the answer the page sends
// back, `cyfr-sign-in/v1`, in the browser, held to
// contracts/vectors/sign_in.json. The page reads the request out of its
// fragment, refuses one that is malformed or past its expiry, signs its
// digest with the passkey the person picks, and puts the answer in the
// fragment of the request's `return`. Checking the answer is the CYFR's.

import {fromB64url} from "./base64url.js"
import {b64, binary, check, digestOf, directoryOrigin, fields, isDigest, isDirectoryUrl, isHome, isIdentifier, isMs, isObject, jcs, protocol, refuse, sha256, utf8} from "./encoding.js"

export const PROTOCOL = "cyfr-sign-in/v1"
export const CHALLENGE_BYTES = 32
export const MAX_FRAGMENT_BYTES = 32768

const REQUIRED = ["protocol", "purpose", "audience", "challenge", "expires_at"]
// A device that is let in has no return: its answer goes to the app on that computer.
const BY_PURPOSE = {sign_in: ["return"], confirm: ["return", "subject"], let_in: ["account", "kid", "name", "athanor"]}
// What a confirm request may carry: the confirmation's record, whose
// digest is its subject, and its title.
const OPTIONAL = {sign_in: [], confirm: ["record", "title"], let_in: []}
/** The most bytes that a title or a name on a request spans. */
const MAX_NAME_BYTES = 255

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
  if (map.purpose === "let_in") {
    check(map, "account", isIdentifier)
    check(map, "kid", isDigest)
    for (const name of ["name", "athanor"]) check(map, name, isName)
    return map
  }
  check(map, "return", (value) => isDirectoryUrl(value) && directoryOrigin(value).origin === map.audience)
  if (Object.hasOwn(map, "subject")) check(map, "subject", isDigest)
  if (Object.hasOwn(map, "record")) check(map, "record", isObject)
  if (Object.hasOwn(map, "title")) check(map, "title", isName)
  else if (Object.hasOwn(map, "record")) refuse("missing_field", {field: "title"})
  return map
}

// What hides in a name or has what is around it read in another order than it is
// written: control characters, and Unicode's bidirectional ones (UAX #9).
const HIDES = /[\p{Cc}\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/u

/** Whether `value` is a title or a name that a request may carry, as Prima reads one (`identity::grammar::text`). */
const isName = (value) => isText(value) && !HIDES.test(value) && utf8(value).length <= MAX_NAME_BYTES

export function isText(value) {
  return typeof value === "string" && value !== "" && ![...value].some((c) => c.charCodeAt(0) < 0x20 || c.charCodeAt(0) === 0x7f)
}

/**
 * The change a confirm request signs, in its own words, once the record it
 * carries is found to be the one it signs: `what`, its title ("Add the
 * program"), with nothing behind it that somebody named; and `facts`, each
 * `[label, lines]`.
 * Every value is the record's, which the request beside it can neither
 * change, add to nor hide. Resolves to null for a sign-in, which changes
 * nothing. Throws for a change that nothing may sign: `missing_field` (record)
 * where the request does not say which it is, and `invalid_field` (record)
 * where the record's digest is not the request's subject or its resource or
 * facts do not read.
 */
export async function named(request) {
  if (request.purpose !== "confirm") return null
  if (!Object.hasOwn(request, "record")) refuse("missing_field", {field: "record"})
  if ((await digestOf(utf8(jcs(request.record)))) !== request.subject) refuse("invalid_field", {field: "record"})
  const {preview} = request.record
  const facts = isObject(preview) ? factsOf(preview) : null
  const named = isObject(preview) && Object.hasOwn(preview, "resource") ? [preview.resource] : []
  if (!facts || !named.every(isText)) refuse("invalid_field", {field: "record"})
  // What it is done to is said where no detail says it, as on the card of the CYFR that asks.
  const unsaid = named.filter((on) => !facts.some(([, lines]) => lines.length === 1 && lines[0] === on))
  return {what: request.title, facts: [...facts, ...unsaid.map((on) => ["On", [on]])]}
}

// A preview's facts (crates/prima/src/confirm.rs): the CYFR
// where the change was asked, then each detail by the labels the preview carries and in their order, or
// by its own name in a record stored without labels. Null for a preview
// whose labels are not one for each detail, or a value that is not text.
function factsOf({athanor, home, details = {}, labels}) {
  if (!isObject(details) || !isText(athanor) || !isText(home)) return null
  const names = Object.keys(details).sort()
  const pairs = labels === undefined ? names.map((name) => [name, name]) : labels
  if (!Array.isArray(pairs) || !pairs.every((pair) => Array.isArray(pair) && pair.length === 2 && pair.every(isText))) return null
  if (JSON.stringify(pairs.map(([name]) => name).sort()) !== JSON.stringify(names)) return null
  const facts = [["CYFR", home], ...pairs.map(([name, label]) => [label, details[name]])].map(([label, value]) => [label, [value].flat()])
  return facts.every(([, lines]) => lines.every(isText)) ? facts : null
}

/** The 32 bytes the passkey signs: SHA-256 of the request's JCS bytes. */
export const digest = (request) => sha256(utf8(jcs(request)))

/**
 * The page's answer from the assertion the passkey made: the request's
 * challenge, the identifier its user handle names, the credential's raw
 * id and the three signed byte fields.
 */
export function answer(request, {identifier, credentialId, authenticatorData, clientData, signature}) {
  return {
    challenge: request.challenge,
    identifier,
    credential_id: b64(credentialId),
    authenticator_data: b64(authenticatorData),
    client_data: b64(clientData),
    signature: b64(signature)
  }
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
