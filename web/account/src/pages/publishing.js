// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/publishing: the keys a person's CYFRs publish with at the registry,
// each of one namespace: made, shown once, listed and ended. What the registry
// is asked is a request signed by the person's passkey (`tokens.*`), one prompt
// each: to list them once the passkey has named the account, and for each
// change.
//
// A key's own text is on this page alone and while it is shown: in nothing the
// browser keeps, in no address, and gone when the person says that they saved it
// or leaves the page. The registry keeps only its hash.
//
// A request with no answer may have been carried out. A key made so has a text
// that nobody saw, so no other is made until the list was read again, where the
// first can be ended.
//
// A passkey that something else removed meanwhile signs nothing more: the
// browser, where it is gone there too, or the registry refuses it, the
// account's log says why, and the page asks for a passkey again.

import {isLabel} from "../registry.js"
import {Refusal, refuse} from "../encoding.js"
import {Unreachable} from "../network.js"
import {here, namedByPasskey, requestByPasskey, stillListed, toldApart} from "./common.js"
import {shownTime} from "../local_time.js"
import {$, attempt, copiesCode, keyRow, only, refusedPasskey, say, showRows, tell} from "../view.js"

/** What a person calls a namespace: an @name, or a publisher's domain. */
const called = (namespace) => (namespace.includes(".") ? namespace : `@${namespace}`)

const when = (time) => shownTime(Date.parse(time))

/** What each of `tokens` is called: its label, with the start of its id where another has the same. */
export const names = (tokens) => toldApart(tokens, ({label}) => label, ({id}) => id.slice(0, 8))

/** How the page lists a key called `name`. */
export const keyLine = (name, {namespace, created_at, last_used_at}) =>
  `${name}, for ${called(namespace)}, made ${when(created_at)}, ${last_used_at ? `last used ${when(last_used_at)}` : "never used"}`

export class Keys {
  constructor(env, place) {
    Object.assign(this, {env, place, session: null, namespaces: [], tokens: [], unsure: null})
  }

  /** The namespaces the account may publish under and its keys, asked of the registry, once the passkey has named the account. */
  async open() {
    this.session ??= await namedByPasskey(this.env, this.place.directory)
    const {namespaces, tokens} = await this.ask("tokens.list", {})
    Object.assign(this, {namespaces, tokens, unsure: null})
  }

  /** A new key of `namespace`, named `label`: resolves to its text, which nothing here keeps. */
  async make(label, namespace) {
    const {token, ...listed} = await this.change("perhaps_made", "tokens.mint", {label, namespace})
    this.tokens = [listed, ...this.tokens]
    return token
  }

  /** End the key `id`; one the registry has not as the account's any more has ended. */
  async end(id) {
    try {
      await this.change("perhaps_ended", "tokens.revoke", {id})
    } catch (error) {
      if (error.reason !== "token_not_found") throw error
    }
    this.tokens = this.tokens.filter((token) => token.id !== id)
  }

  /** `ask` for what changes the list: with no answer nobody knows it, which `unsure` says, the refusal `reason`, until it is read again. */
  async change(reason, operation, body) {
    try {
      return await this.ask(operation, body)
    } catch (error) {
      if (!(error instanceof Unreachable)) throw error
      this.unsure = new Refusal(reason)
      throw this.unsure
    }
  }

  async ask(operation, body) {
    const {registry} = this.place
    try {
      return await registry.tokens(operation, await requestByPasskey(this.env, registry, this.session, operation, body))
    } catch (error) {
      // The clocks differ, or the answer to the prompt was slow.
      if (error instanceof Refusal && error.reason === "expired") refuse("timed_out")
      if (refusedPasskey(error) || error.reason === "bad_signature") {
        const removed = await stillListed(this.place, this.session).then(() => false, ({reason}) => reason === "unknown_passkey")
        if (removed) refuse("unknown_passkey")
      }
      throw error
    }
  }
}

export async function run(doc, env) {
  let keys
  try {
    keys = new Keys(env, await here(env))
  } catch (error) {
    tell(doc, "refused-text", error)
    only(doc, "refused")
    return
  }
  only(doc, "ask")
  // Where a key is good, by the names a CYFR's own pages ask for them: in words, until the registry said its host.
  const {registry} = keys.place
  const placed = (said) => Object.entries(said).forEach(([id, text]) => ($(doc, id).textContent = text))
  placed({"for-host": `the registry of ${registry.host}`, "to-host": "of that registry", "to-address": "of that registry"})
  registry.publishes().then((host) => host && placed({"for-host": host, "to-host": host, "to-address": `https://${host}`}))

  const label = $(doc, "label")
  const namespace = $(doc, "namespace")
  const look = $(doc, "look")
  const makeKey = $(doc, "make-key")

  const draw = () => {
    const shown = names(keys.tokens)
    const rows = keys.tokens.map((token, at) =>
      keyRow(doc, {kid: token.id, label: keyLine(shown[at], token)}, (button) => act(button, () => keys.end(token.id).then(draw)), {
        press: "End",
        question: `End ${shown[at]}? Nothing can be published with it any more. What is published stays.`
      })
    )
    $(doc, "no-keys").hidden = rows.length > 0
    showRows(doc, rows)
    $(doc, "make").hidden = keys.namespaces.length === 0
    $(doc, "no-name").hidden = keys.namespaces.length > 0
    const chosen = namespace.value
    namespace.replaceChildren(
      ...keys.namespaces.map((held) => {
        const option = doc.createElement("option")
        option.value = held.namespace
        option.textContent = called(held.namespace)
        return option
      })
    )
    namespace.value = (keys.namespaces.find((held) => held.namespace === chosen) ?? keys.namespaces[0])?.namespace ?? ""
    only(doc, "list")
  }

  // `action` of `button` on the list. While the list is not known, that stays
  // said beside "Look again", and no key is made.
  const act = async (button, action) => {
    await attempt(doc, button, "list-error", () => action().catch(anew))
    look.hidden = !keys.unsure
    makeKey.disabled = Boolean(keys.unsure)
    if (!keys.unsure) return
    if ($(doc, "list-error").hidden) tell(doc, "list-error", keys.unsure)
    if (button === makeKey) look.focus()
  }

  // The passkey in use was removed: another is asked for.
  const anew = (error) => {
    if (error.reason !== "unknown_passkey") throw error
    keys = new Keys(env, keys.place)
    only(doc, "ask")
    tell(doc, "ask-error", error)
  }
  const open = $(doc, "open")
  open.addEventListener("click", () => attempt(doc, open, "ask-error", () => keys.open().then(draw).catch(anew)))
  look.addEventListener("click", () => act(look, () => keys.open().then(draw)))

  // The key's text is on the page from here until it is saved or the page left.
  const forget = () => {
    $(doc, "key").textContent = ""
    copiesCode($(doc, "copy"))
  }
  // How often the page was left: a key that is made meanwhile is shown to nobody who comes back to it.
  let left = 0
  const make = async () => {
    const name = label.value.trim()
    if (!name) refuse("label_empty")
    if (!isLabel(name)) refuse("label_invalid")
    const before = left
    const key = await keys.make(name, namespace.value)
    label.value = ""
    draw()
    if (left !== before) return say(doc, "list-error", `You left this page before your new key could be shown. Make another, and end this one: ${name}`)
    $(doc, "key").textContent = key
    copiesCode($(doc, "copy"), key)
    only(doc, "made")
  }
  makeKey.addEventListener("click", () => act(makeKey, make))

  $(doc, "saved").addEventListener("click", () => {
    forget()
    say(doc, "list-error", "")
    draw()
  })
  env.leaving(() => {
    left++
    forget()
    if (!$(doc, "made").hidden) draw()
  })
}
