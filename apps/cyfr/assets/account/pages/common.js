// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the pages that change an account share: the directory this page
// is served by, an account named by a passkey, an entry signed by it, and
// a new passkey made for an account.

import {Refusal, b64, jcs, refuse} from "../encoding.js"
import {attach, challenge, passkeyAdded, userId} from "../identity.js"
import {directory, readConfig, registry} from "../network.js"
import {isHandle} from "../registry.js"
import {shownTime} from "../../js/local_time.js"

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

/**
 * The account a passkey names: a discoverable assertion over a page-local
 * challenge, whose user handle names the account, then its log, which
 * must list that passkey.
 */
export async function namedByPasskey(env, dir) {
  const picked = await env.passkeys.assert({challenge: env.random(32)})
  if (!picked.identifier) refuse("no_account")
  const {state, entries} = await dir.read(picked.identifier)
  const passkey = state.keys.find((key) => key.kind === "passkey" && key.credential_id === b64(picked.credentialId))
  if (!passkey) refuse("unknown_passkey")
  return {identifier: picked.identifier, state, entries, passkey, credentialId: picked.credentialId}
}

/** `entry` signed by the session's passkey: a second assertion, restricted to it, over the entry's challenge. */
export async function signedByPasskey(env, session, entry) {
  const made = await env.passkeys.assert({challenge: await challenge(entry), allow: [session.credentialId]})
  return attach(entry, {authenticator_data: made.authenticatorData, client_data: made.clientData, signature: made.signature})
}

/** Check that `name` is the account `identifier`'s own, as the registry answers it: throws `name_invalid` or `name_elsewhere`. */
export async function ownName(place, identifier, name) {
  if (!isHandle(name)) refuse("name_invalid")
  const found = await place.registry.handle(name)
  if (found.answer?.identifier !== identifier) refuse("name_elsewhere")
}

/**
 * A new passkey for the account `identifier`, shown as its name `name`,
 * which the caller has checked is the account's own (`ownName`): the
 * `add_key` fields it is listed by, for the page's own signer to sign.
 * `exclude`, raw credential ids, are the passkeys it may not replace
 * (`passkeys().create`).
 */
export async function newPasskey(env, identifier, name, exclude = []) {
  return passkeyAdded(await env.passkeys.create({userId: userId(identifier), name: `@${name}`, challenge: env.random(32), exclude}))
}

/**
 * Append `entry` and answer the log read after it. A `retry` of an entry
 * whose response or read was lost reads first: when the log already holds
 * it, it is not sent again; otherwise the same bytes are, and the
 * directory's `exists` is success. An entry is worth sending again only
 * while its outcome is unknown: when the directory answers the append
 * with a refusal, `refused()` is called, so the caller drops it, and the
 * refusal is thrown.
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
    if (error instanceof Refusal) refused()
    throw error
  }
  return dir.read(identifier)
}

/** A key's short code, as a device shows it: the first 16 hex digits of its kid. */
export const shortCode = (kid) => kid.slice("sha256:".length, "sha256:".length + 16)

/** When each listed key was added: the `at` of the entry that listed it last. */
export function addedAt(entries) {
  const at = new Map()
  for (const entry of entries) {
    if (entry.kind === "add_key") at.set(entry.key.kid, entry.at)
    if (entry.kind === "recover") for (const key of entry.keys) at.set(key.kid, entry.at)
  }
  return at
}

const KINDS = {passkey: "Passkey", device: "Device"}

/**
 * How the pages list one key: its kind, short code and when it was added,
 * in the one form a person reads a time (`shownTime/2`).
 */
export function keyLabel({kind, code, added, current}, locale = undefined) {
  const at = added === undefined ? null : shownTime(added, locale)
  return `${KINDS[kind]} ${code}${current ? " (the passkey in use)" : ""}${at === null ? "" : `, added ${at}`}`
}
