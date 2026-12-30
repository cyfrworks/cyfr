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
// that nobody saw, so the page offers to look again, where it can be ended.

import {isLabel} from "../registry.js"
import {Refusal, refuse} from "../encoding.js"
import {Unreachable, readConfig} from "../network.js"
import {here, namedByPasskey, requestByPasskey} from "./common.js"
import {askTerms} from "./terms.js"
import {shownTime} from "../local_time.js"
import {$, attempt, copyCode, keyRow, only, say, tell} from "../view.js"

/** What a person calls a namespace: an @name, or a publisher's domain. */
const called = (namespace) => (namespace.includes(".") ? namespace : `@${namespace}`)

const when = (time) => shownTime(Date.parse(time))

/** How the page lists a key. */
export const keyLine = ({label, namespace, created_at, last_used_at}) =>
  `${label}, for ${called(namespace)}, made ${when(created_at)}, ${last_used_at ? `last used ${when(last_used_at)}` : "never used"}`

export class Keys {
  constructor(env, place) {
    Object.assign(this, {env, place, session: null, namespaces: [], tokens: []})
  }

  /** The namespaces the account may publish under and its keys, asked of the registry, once the passkey has named the account. */
  async open() {
    this.session ??= await namedByPasskey(this.env, this.place.directory)
    const {namespaces, tokens} = await this.ask("tokens.list", {})
    Object.assign(this, {namespaces, tokens})
  }

  /** A new key of `namespace`, named `label`: resolves to its text, which nothing here keeps. */
  async make(label, namespace) {
    const {token, ...listed} = await this.ask("tokens.mint", {label, namespace})
    this.tokens = [listed, ...this.tokens]
    return token
  }

  /** End the key `id`; one the registry has not as the account's any more has ended. */
  async end(id) {
    try {
      await this.ask("tokens.revoke", {id})
    } catch (error) {
      if (error.reason !== "token_not_found") throw error
    }
    this.tokens = this.tokens.filter((token) => token.id !== id)
  }

  accept(version) {
    return this.ask("policy.accept", {policy_version: version})
  }

  async ask(operation, body) {
    const {registry} = this.place
    const bytes = await requestByPasskey(this.env, registry, this.session, operation, body)
    try {
      return await (operation === "policy.accept" ? registry.send(operation, bytes) : registry.tokens(operation, bytes))
    } catch (error) {
      // The clocks differ, or the answer to the prompt was slow.
      if (error instanceof Refusal && error.reason === "expired") refuse("timed_out")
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

  const label = $(doc, "label")
  const namespace = $(doc, "namespace")
  const look = $(doc, "look")

  const draw = () => {
    const rows = keys.tokens.map((token) =>
      keyRow(doc, {kid: token.id, label: keyLine(token)}, (button) => act(button, () => keys.end(token.id)), {
        press: "End",
        question: `End ${token.label}? Nothing can be published with it any more. What is published stays.`
      })
    )
    $(doc, "keys").replaceChildren(...rows)
    $(doc, "no-keys").hidden = rows.length > 0
    $(doc, "make").hidden = keys.namespaces.length === 0
    $(doc, "no-name").hidden = keys.namespaces.length > 0
    look.hidden = true
    only(doc, "list")
  }

  const act = (button, action) =>
    attempt(doc, button, "list-error", async () => {
      try {
        await action()
      } catch (error) {
        if (error instanceof Unreachable) look.hidden = false
        throw error
      }
      draw()
    })

  const open = $(doc, "open")
  open.addEventListener("click", () =>
    attempt(doc, open, "ask-error", async () => {
      await keys.open()
      const chosen = namespace.value
      namespace.replaceChildren(
        ...keys.namespaces.map((held) => {
          const option = doc.createElement("option")
          option.value = held.namespace
          option.textContent = called(held.namespace)
          return option
        })
      )
      namespace.value = keys.namespaces.find((held) => held.namespace === chosen)?.namespace ?? keys.namespaces[0]?.namespace ?? ""
      draw()
    })
  )
  look.addEventListener("click", () => act(look, () => keys.open()))

  // The key's text is on the page from here until it is saved or the page left.
  const forget = () => {
    $(doc, "key").textContent = ""
    $(doc, "copy").onclick = null
  }
  const make = async () => {
    const name = label.value.trim()
    if (!name) refuse("label_empty")
    if (!isLabel(name)) refuse("label_invalid")
    const key = await keys.make(name, namespace.value)
    label.value = ""
    draw()
    $(doc, "key").textContent = key
    $(doc, "copy").textContent = "Copy"
    $(doc, "copy").onclick = () => copyCode($(doc, "copy"), key)
    only(doc, "made")
  }
  // The registry asks for its current terms: they are read anew, and the key is
  // made once they are accepted.
  const termsFirst = async (error) => {
    const {policy} = error.reason === "policy_required" ? await readConfig(env.origin, env.fetch) : {}
    if (!policy) throw error
    terms(policy)
  }
  const makeKey = $(doc, "make-key")
  const press = () =>
    attempt(doc, makeKey, "list-error", () =>
      make().catch((error) => {
        if (error instanceof Unreachable) look.hidden = false
        return termsFirst(error)
      })
    )
  makeKey.addEventListener("click", press)
  const terms = askTerms(doc, env, async (version) => {
    try {
      await keys.accept(version)
    } catch (error) {
      return termsFirst(error)
    }
    only(doc, "list")
    return press()
  })

  $(doc, "saved").addEventListener("click", () => {
    forget()
    say(doc, "list-error", "")
    draw()
  })
  env.leaving(() => {
    forget()
    if (!$(doc, "made").hidden) draw()
  })
}
