// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the pages that change an account share: the directory this page
// is served by, an account named by a passkey, an entry signed by it, and
// a new passkey made for an account.

import {Refusal, b64, directoryOrigin, jcs, refuse, sha256, unb64} from "../encoding.js"
import {attach, challenge, next, passkeyAdded, userId} from "../identity.js"
import {compose, sent, signingBytes} from "../registry.js"
import {directory, readConfig, registry} from "../network.js"
import {verifyAssertion} from "../webauthn.js"
import {shownTime} from "../local_time.js"
import {ASKS_WITH_SIGNED} from "../browser_asks.js"
import {unfinished} from "../unfinished.js"
import {$, only, refusedPasskey, say} from "../view.js"
import MAKERS from "../passkey_makers.json" with {type: "json"}

/**
 * This page's configuration, directory and registry. A configuration
 * whose directory is at another origin is refused: a passkey made here
 * signs only for this host.
 */
export async function here(env) {
  const config = await readConfig(env.origin, env.fetch)
  if (new URL(config.directory).origin !== env.origin) refuse("bad_config")
  return {config, directory: directory(config.directory, env.fetch), registry: registry(config.registry, env.fetch)}
}

/** The longest a browser's timer waits: one set for longer runs at once. */
const LONGEST_TIMER_MS = 2 ** 31 - 1

const proofOf = ({authenticatorData, clientData, signature}) => ({authenticator_data: authenticatorData, client_data: clientData, signature})

/**
 * An assertion over `challenge` by whichever passkey the person picks. A
 * browser that gives none does not say why: the person closed its picker, or
 * it holds no passkey of theirs any more, as after one was removed. So
 * `none_picked` names both.
 */
export async function pickedPasskey(env, challenge) {
  try {
    return await env.passkeys.assert({challenge})
  } catch (error) {
    if (refusedPasskey(error)) refuse("none_picked")
    throw error
  }
}

/**
 * An assertion over `challenge` by the passkey that is known beforehand
 * (`own`, its account's `identifier` and `key`), that one alone and for that
 * account, or, with none, by whichever the person picks. One of those that this
 * browser made for an account that is not there is refused, as what it is
 * (`unfinished.js`): of that one alone the account service is asked here.
 */
export async function answeredBy(env, challenge, own = null) {
  if (!own) {
    const picked = await pickedPasskey(env, challenge)
    const why = await unfinished(env).why(picked, async () => (await here(env)).directory)
    return why ? refuse(why) : picked
  }
  const answer = await env.passkeys.assert({challenge, allow: [unb64(own.key.credential_id, 1, 1023)]})
  return {...answer, identifier: own.identifier}
}

/**
 * The account a passkey proves: an assertion over a challenge (`answeredBy`),
 * drawn for it alone unless `asked` is what it signs, whose user handle names
 * the account where the person picked it, then its log, which is there
 * (`no_such_account`) and must list that passkey, and the assertion verified by the key listed. An assertion that does
 * not verify is `not_proven`. `answer` is the assertion.
 */
export async function namedByPasskey(env, dir, own = null, asked = env.random(32)) {
  const picked = await answeredBy(env, asked, own)
  if (!picked.identifier) refuse("no_account")
  const {state, entries} = await dir.read(picked.identifier).catch((error) => {
    throw error.reason === "not_found" && !own ? new Refusal("no_such_account") : error
  })
  const passkey = state.keys.find((key) => key.kind === "passkey" && key.credential_id === b64(picked.credentialId))
  if (!passkey) refuse("unknown_passkey")
  const {origin, host} = directoryOrigin(dir.url)
  if ((await verifyAssertion(proofOf(picked), unb64(passkey.pub, 65), asked, origin, host)) !== "ok") refuse("not_proven")
  return {identifier: picked.identifier, state, entries, passkey, answer: picked}
}

/**
 * Run `ends` once, as soon as the time `expiresAt` of what was asked is
 * over: also while somebody only looks at the page, or comes back to it after
 * the computer slept. Answers whether it is over, which it stays.
 */
export function untilOver(doc, env, expiresAt, ends) {
  let over = false
  const isOver = () => {
    if (!over && env.now() >= expiresAt) {
      over = true
      ends()
    }
    return over
  }
  const waits = () => isOver() || env.after(Math.min(expiresAt - env.now(), LONGEST_TIMER_MS), waits)
  doc.addEventListener("visibilitychange", isOver)
  waits()
  return isOver
}

/**
 * The end of a page that signs what the app asked. It shows `signed` once
 * `hands` was given the link that hands the app what was signed, which the app
 * takes until `expiresAt`. From then on a prompt that is still open gives
 * nothing any more, and the page shows `over` where it handed nothing over, and
 * `handed` where it did: only the app knows whether it took that, so the words
 * there are true either way. Return leads back to the app, by that link or by
 * `none`, and is a button, over which no browser shows where it leads. The
 * page's address, `own`, holds the request no more: loaded again, or found in
 * the browser's history, it asks nobody anything.
 */
export function endsForApp(doc, env, own, {expiresAt, none}) {
  const back = $(doc, "return")
  let link
  const ends = (section, leads) => {
    link = leads
    env.readdress(own)
    say(doc, "opens", section === "signed" ? ASKS_WITH_SIGNED : "")
    back.hidden = false
    // An open prompt holds the page's other buttons.
    back.disabled = false
    only(doc, section)
  }
  const isOver = untilOver(doc, env, expiresAt, () => ends(link === undefined ? "over" : "handed", none))
  back.addEventListener("click", () => {
    isOver()
    env.navigate(link)
  })
  return {
    isOver,
    hands(signed) {
      if (isOver()) return
      ends("signed", signed)
      env.navigate(signed)
    }
  }
}

/** The raw credential id of the session's passkey. */
const ownId = ({passkey}) => unb64(passkey.credential_id, 1, 1023)

/** `entry` signed by the session's passkey: a second assertion, restricted to it, over the entry's challenge. */
export async function signedByPasskey(env, session, entry) {
  const made = await env.passkeys.assert({challenge: await challenge(entry), allow: [ownId(session)]})
  return attach(entry, proofOf(made))
}

/** The bytes of the registry request `operation` of the session's account, signed by its passkey: a second assertion, restricted to it, over the request's. */
export async function requestByPasskey(env, registry, session, operation, body) {
  const request = compose({
    registry: registry.host,
    operation,
    identifier: session.identifier,
    signer: session.passkey.kid,
    nonce: env.random(16),
    now: env.now(),
    body
  })
  const made = await env.passkeys.assert({challenge: await sha256(signingBytes(request)), allow: [ownId(session)]})
  if (env.now() >= request.expires_at) refuse("timed_out")
  return sent({...request, sig: Object.fromEntries(Object.entries(proofOf(made)).map(([part, bytes]) => [part, b64(bytes)]))})
}

/** The entry that adds the device key `device` to the session's account, signed by its passkey. */
export const deviceAdded = (env, session, device) =>
  signedByPasskey(env, session, next(session.state, "add_key", {key: device}, {at: env.now(), signer: session.passkey.kid}))

/** What a person calls the account `identifier`: its name as the registry answers it, or the identifier of one with none. */
export async function shownName(place, identifier) {
  const found = await place.registry.nameOf(identifier)
  if (found.answer) return `@${found.answer.handle}`
  return found.error === "handle_not_found" ? identifier : refuse(found.error)
}

/** The end of an account's identifier, by which people tell two accounts apart: as the CYFR app writes it (`account`, web/prism/shared/src/names.ts). */
const tail = (identifier) => `…${identifier.slice(-8)}`

/** Whose account it is: what it is `called` (`shownName`) and the end of its identifier. */
export const accountSaid = ({identifier, called}) => (called === identifier ? `(${tail(identifier)})` : `${called} (${tail(identifier)})`)

/**
 * Say who a person is by now, in the element `<id>-name` (`accountSaid`), and
 * the end of the identifier again in `<id>-tail`, beside the words that say
 * what it is.
 */
export function showAccount(doc, id, {identifier, called}) {
  $(doc, `${id}-name`).textContent = accountSaid({identifier, called})
  $(doc, `${id}-tail`).textContent = tail(identifier)
}

/**
 * A new passkey for the account `identifier`, shown as `name`
 * (`shownName`): the `add_key` fields it is listed by, for the page's own
 * signer to sign. `exclude`, raw credential ids, are the passkeys it may
 * not replace (`passkeys().create`).
 */
export async function newPasskey(env, identifier, name, exclude = []) {
  return passkeyAdded(await env.passkeys.create({userId: userId(identifier), name, challenge: env.random(32), exclude}))
}

/** The passkeys that `state` lists, by their raw credential ids: none that an authenticator is to replace with a new one. */
export const listedPasskeys = ({keys}) => keys.filter(({kind}) => kind === "passkey").map(({credential_id}) => unb64(credential_id, 1, 1023))

/**
 * Append `entry` and answer the log read after it. A `retry` of an entry
 * whose response or read was lost reads first: when the log already holds
 * it, it is not sent again; otherwise the same bytes are, and the
 * directory's `exists` is success. An entry is worth sending again only
 * while its outcome is unknown, or the directory was asked too often to look
 * at it: when it answers the append with any other refusal, `refused()` is
 * called, so the caller drops it, and the refusal is thrown.
 */
export async function appendOnce(dir, identifier, entry, retry, refused = () => {}) {
  if (retry) {
    const read = await dir.read(identifier)
    const held = read.entries[entry.seq]
    if (held && jcs(held) === jcs(entry)) return read
  }
  try {
    await dir.append(identifier, entry)
  } catch (error) {
    if (error instanceof Refusal && error.reason !== "rate_limited") refused()
    throw error
  }
  return dir.read(identifier)
}

/**
 * The taking of the key `kid` off the session's account, by an entry its
 * passkey signs, on the log as it is at the press: which must still list the
 * passkey. May be called again until it resolves, to the log read last: an
 * entry whose outcome is unknown is kept, and sent again unchanged. A key that
 * the log lists no more is asked nothing about.
 */
export function removing(env, place, session, kid) {
  let kept = null
  return async () => {
    const retry = kept !== null
    if (!retry) {
      const read = await stillListed(place, session)
      if (!read.state.keys.some((key) => key.kid === kid)) return read
      kept = await signedByPasskey(env, session, next(read.state, "remove_key", {kid}, {at: env.now(), signer: session.passkey.kid}))
    }
    const read = await appendOnce(place.directory, session.identifier, kept, retry, () => (kept = null))
    kept = null
    return read
  }
}

/** The log of the session's account as it is now, which must still list the passkey in use: throws `unknown_passkey`. */
export async function stillListed(place, {identifier, passkey}) {
  const read = await place.directory.read(identifier)
  return read.state.keys.some(({kid}) => kid === passkey.kid) ? read : refuse("unknown_passkey")
}

/** A key's short code, by which people tell two keys apart: the first 16 hex digits of its kid, in groups of four. */
export const shortCode = (kid) => kid.slice("sha256:".length, "sha256:".length + 16).match(/.{4}/g).join(" ")

/** How each of `items` is called, in their order: its `text`, ended with its `code` where another's reads alike. */
export const toldApart = (items, text, code) =>
  items.map((item) => (items.filter((other) => text(other) === text(item)).length > 1 ? `${text(item)} (${code(item)})` : text(item)))

/** When each listed key was added, the `at` of the entry that listed it last, and a passkey's maker where that entry named one this page knows. */
function addedAt(entries) {
  const added = new Map()
  for (const entry of entries) {
    if (entry.kind === "add_key") added.set(entry.key.kid, {at: entry.at, maker: MAKERS[entry.aaguid]})
    if (entry.kind === "recover") for (const key of entry.keys) added.set(key.kid, {at: entry.at})
  }
  return added
}

/**
 * The keys an account's log lists, each with the `label` the pages list it
 * by (`keyLabel`); `current` is the kid of the passkey in use, where one is.
 * Keys whose labels read alike end them with their short codes.
 */
export function listing({state, entries}, current = null) {
  const added = addedAt(entries)
  const keys = state.keys.map(({kid, kind}) => {
    const key = {kid, kind, ...added.get(kid), current: kid === current}
    return {...key, label: keyLabel(key)}
  })
  const labels = toldApart(keys, ({label}) => label, ({kid}) => shortCode(kid))
  return keys.map((key, at) => ({...key, label: labels[at]}))
}

/**
 * How the pages list one key: a passkey by its maker, a device by its short
 * code, and when it was added, in the one form a person reads a time
 * (`shownTime/2`).
 */
export function keyLabel({kid, kind, maker, at, current}, locale = undefined) {
  const what = kind === "device" ? `Device ${shortCode(kid)}` : maker ? `${maker} passkey` : "Passkey"
  return `${what}${current ? " (the passkey in use)" : ""}, added ${shownTime(at, locale)}`
}
