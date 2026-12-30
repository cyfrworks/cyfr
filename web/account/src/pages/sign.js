// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/sign#<request>: a CYFR's request signed with the
// passkey the person picks, and the answer sent to the request's
// `return`. The page names no account (the browser's passkey picker does)
// and sends nothing to its own server for a sign-in or a confirmation; a
// registry signature reads the account's log first, since the registry
// request it signs names the passkey's kid. The recovery code is always
// offered, its page carrying the request (`recover.js`): a passkey this
// browser holds may be on no account, which the CYFR alone finds. A sign-in
// also offers, from the start, two ways more. A person with no account goes
// to the page that makes one, which carries the request too (`new.js`). One
// whose account is on the CYFR app or a box and on no passkey of this
// browser makes a passkey here (`offer`): the person names the account, and
// the new passkey goes back to the CYFR, which shows its code for a device
// of the account to add it.

import {fromB64url} from "../base64url.js"
import {b64, refuse} from "../encoding.js"
import {keyOf, userId} from "../identity.js"
import {here, readName} from "./common.js"
import {answer, digest, fragment, named, newPasskey, parseFragment, readRequest} from "../sign_in.js"
import {$, attempt, cyfrAt, factRow, only, say, tell} from "../view.js"

// Each operation in words, naming every field of the body it signs.
const OPERATIONS = {
  "handle.claim": ({handle}, at) => `Claim the name @${handle} at ${at}`,
  "policy.accept": ({policy_version}, at) => `Accept the terms (version ${policy_version}) at ${at}`,
  "tokens.mint": ({label}, at) => `Create a publishing token named “${label}” at ${at}`,
  "appeal.file": ({action_type, action_ref, argument}, at) => `Appeal the ${action_type} ${action_ref} at ${at}, saying: “${argument}”`,
  "publisher.claim": ({slug}, at) => `Claim the publisher name ${slug} at ${at}`,
  "publisher.verify": ({slug, label}, at) => `Confirm the publisher name ${slug} at ${at}, with a publishing token named “${label}”`
}

/** What the person is asked to sign, in words. */
export function describe(request) {
  if (request.purpose === "sign_in") return `Sign in to ${cyfrAt(request.audience)}`
  if (request.purpose === "confirm") return "Confirm a change to your CYFR"
  const {operation, body, registry} = request.registry_request
  return OPERATIONS[operation](body, registry)
}

/**
 * Draw `request` where a person decides on it: what it asks in the element
 * `id`, the facts of the change it signs (`change`, `named`'s answer) in
 * `<id>-facts`, and under them, in `<id>-by`, the CYFR that asks and gets
 * the answer. A registry request's signature covers no CYFR, so whoever
 * gets it can use it: the person is the one who stops a stranger's.
 */
export function showAsked(doc, id, request, change) {
  $(doc, id).textContent = change ? change.what : describe(request)
  $(doc, `${id}-facts`).replaceChildren(...(change ? change.facts : []).flatMap((fact) => factRow(doc, fact)))
  $(doc, `${id}-by`).textContent = `Asked by ${cyfrAt(request.audience)}, where your answer goes. Close this page if you did not expect that.`
}

/** Whether the time of `request`, or of the registry request it holds, has passed at `now`. */
export const isLate = (request, now) => now >= Math.min(request.expires_at, request.registry_request?.expires_at ?? Infinity)

/** `request` while its time at `now` has not passed: throws `expired`, carrying the request. */
function current(request, now) {
  if (isLate(request, now)) refuse("expired", {request})
  return request
}

/** The request a fragment carries, refused when malformed (`bad_link`) or past its expiry at `now`. */
export function readSigned(text, now) {
  return current(readRequest(parseFragment(text)), now)
}

/**
 * Go to `request`'s return with the answer `answered()` resolves to, its
 * URL, if the request's time lasts until then: a prompt left waiting past
 * it sends nothing.
 */
export async function goBack(request, env, answered) {
  current(request, env.now())
  const url = await answered()
  current(request, env.now())
  env.navigate(url)
}

/**
 * Sign `request` and resolve to the URL the browser goes to: its `return`
 * with the answer in the fragment. A registry request is signed by a
 * passkey of the account it names: with one passkey listed that one is
 * asked; with several, the person first picks one over a page-local
 * challenge, since the digest names the signer before it is signed. With
 * `made`, a passkey this page has just added (`{identifier, key}`), that
 * one alone is asked, and the answer names its account.
 */
export async function sign(request, env, made = null) {
  if (request.purpose !== "registry") {
    // A record that is not the one the request signs is never signed.
    await named(request)
    const allow = made ? [fromB64url(made.key.credential_id)] : undefined
    const assertion = await env.passkeys.assert({challenge: await digest(request), allow})
    const identifier = made?.identifier ?? assertion.identifier
    if (!identifier) refuse("no_account")
    return `${request.return}#${fragment(answer(request, {...assertion, identifier}))}`
  }

  const place = await here(env)
  const {state} = await place.directory.read(request.registry_request.identifier)
  const listed = state.keys.filter((key) => key.kind === "passkey")
  if (listed.length === 0) refuse("no_passkey")
  let chosen = made?.key ?? listed[0]
  if (!made && listed.length > 1) {
    const picked = await env.passkeys.assert({challenge: env.random(32), allow: listed.map((key) => fromB64url(key.credential_id))})
    chosen = listed.find((key) => key.credential_id === b64(picked.credentialId))
    if (!chosen) refuse("unknown_passkey")
  }
  const assertion = await env.passkeys.assert({challenge: await digest(request, chosen.kid), allow: [fromB64url(chosen.credential_id)]})
  // An assertion restricted to a credential may carry no user handle; the
  // account is then the one the registry request names.
  const identifier = assertion.identifier ?? request.registry_request.identifier
  return `${request.return}#${fragment(answer(request, {...assertion, identifier}, chosen.kid))}`
}

/**
 * A passkey made in this browser for the account that holds the name
 * `typed`, offered to the CYFR that sent the sign-in `request`: resolves to
 * the URL of its `return` with the new passkey in the fragment. Throws as
 * `readName` does, and `name_unknown` for a name no account holds.
 */
export async function offer(request, typed, env) {
  const name = readName(typed)
  const place = await here(env)
  const identifier = (await place.registry.handle(name)).answer?.identifier
  if (!identifier) refuse("name_unknown")
  const {credentialId, pub} = await env.passkeys.create({userId: userId(identifier), name: `@${name}`, challenge: env.random(32)})
  return `${request.return}#${fragment(newPasskey(request, identifier, await keyOf({pub, credentialId})))}`
}

export async function run(doc, env) {
  let request
  try {
    request = readSigned(env.location.hash.slice(1), env.now())
    // Nothing to press is shown before the change is: a record is drawn, or
    // refuses the request, once it is found to be the one it signs or not.
    showAsked(doc, "what", request, await named(request))
  } catch (error) {
    tell(doc, "refused-text", error)
    only(doc, "refused")
    return
  }
  $(doc, "recover-link").setAttribute("href", `recover#request=${env.location.hash.slice(1)}`)
  $(doc, "new-link").setAttribute("href", `new#request=${env.location.hash.slice(1)}`)
  // What went wrong before is not said again by coming back to it.
  const turn = (section, errorId) => {
    say(doc, errorId, "")
    only(doc, section)
  }
  $(doc, "offer-start").addEventListener("click", () => turn("offer", "offer-error"))
  $(doc, "offer-back").addEventListener("click", () => turn("ask", "ask-error"))
  const make = $(doc, "offer-make")
  make.addEventListener("click", () =>
    attempt(doc, make, "offer-error", () => goBack(request, env, () => offer(request, $(doc, "offer-name").value, env)))
  )
  for (const way of ["new-way", "offer-way"]) $(doc, way).hidden = request.purpose !== "sign_in"
  only(doc, "ask")
  const button = $(doc, "use-passkey")
  button.addEventListener("click", () => attempt(doc, button, "ask-error", () => goBack(request, env, () => sign(request, env))))
}
