// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/recover#: an account changed with its recovery code (plan §7).
// The code is read into the account's identifier and recovery key, and the
// log, which must list that key, is read. What follows is what the page was
// opened for:
//
// - in the CYFR app's account window, with `app=1`, the app's sign-in
//   (app_sign_in.js): the code signs the app's key on, unless the account
//   lists a key this computer holds, and the page ends there. A try that
//   fails is made again from the code, and finds on the log whatever the
//   last one landed;
// - with `request=`, a CYFR's request the sign page sent along, which the
//   page names: a passkey is made in this browser, and that one alone, for
//   that account, answers the request, a sign-in at once, and any other
//   once the person presses for it, under what it signs. A request that
//   runs out meanwhile leaves the passkey added;
// - by itself, the account's own page: add a passkey, remove a key, add
//   another recovery code, or replace everything.
//
// Each change is made on the log as it is when the person asks for it, read
// again then: another tab or device may have changed the account meanwhile.
// A new code is shown and saved before the entry naming it is submitted.
// Every entry is signed by the recovery key and kept until it lands: a lost
// response sends the same bytes again, and `exists` is success. The keys
// stay in page memory and are dropped when the page closes.

import {APP_TITLE, listedOf, readAppSignIn} from "../app_sign_in.js"
import {refuse} from "../encoding.js"
import {next, signWith} from "../identity.js"
import {codeFor, drawRecovery, readCode} from "../recovery.js"
import {readDevice} from "./add.js"
import {appendOnce, endAppSignIn, here, listing, newPasskey, shownName} from "./common.js"
import {goBack, readSigned, showAsked, sign} from "./sign.js"
import {$, attempt, copyCode, drawCode, keyRow, only, say, tell} from "../view.js"

export class Recovery {
  /** The account a typed code recovers; throws `not_a_code`, `typo` or `code_replaced`. */
  static async open(env, place, text) {
    const {identifier, key} = await readCode(text)
    const recovery = new Recovery(env, place, identifier, key)
    await recovery.reread()
    return recovery
  }

  constructor(env, place, identifier, key) {
    Object.assign(this, {env, place, identifier, key, state: null, entries: null, fresh: null, pending: null, landed: null, called: null})
  }

  /** The log as it is now, which must still list this code's key: throws `code_replaced`. */
  async reread() {
    const read = await this.place.directory.read(this.identifier)
    if (!read.state.recovery.includes(this.key.pubText)) refuse("code_replaced")
    Object.assign(this, read)
  }

  /** What a person calls the account (`shownName`), asked once. */
  async name() {
    return (this.called ??= await shownName(this.place, this.identifier))
  }

  /**
   * A new passkey for the account, shown as its name. A person here holds
   * no passkey to keep, so none is excluded from being replaced. The log is
   * read before the passkey is made and again after its prompt, which a
   * person may leave waiting. One made and then refused is on no account:
   * `made_not_added` says so; one whose entry's outcome is unknown stays
   * pending.
   */
  async addPasskey() {
    await this.reread()
    const own = await newPasskey(this.env, this.identifier, await this.name())
    try {
      await this.reread()
      await this.submit(await this.sign("add_key", own))
    } catch (error) {
      if (this.pending) throw error
      refuse("made_not_added")
    }
  }

  /** The device key `device` signed onto the account. */
  async addDevice(device) {
    return this.submit(await this.sign("add_key", {key: device}))
  }

  /** A key removed, unless something else removed it meanwhile. */
  async removeKey(kid) {
    await this.reread()
    if (this.state.keys.some((key) => key.kid === kid)) await this.submit(await this.sign("remove_key", {kid}))
  }

  /** Draw a new code; it is shown and saved before `addCode` or `replace` names it. */
  async drawCode() {
    this.fresh = await drawRecovery(this.env.random)
    const code = await codeFor(this.identifier, this.fresh.secret)
    this.fresh.secret.fill(0)
    return code
  }

  async addCode() {
    await this.reread()
    return this.submit(await this.sign("add_recovery", {recovery: [...this.state.recovery, this.fresh.key.pubText]}))
  }

  /** Every key removed and the new code the only one: the account starts again from that code. */
  async replace() {
    await this.reread()
    return this.submit(await this.sign("recover", {keys: [], recovery: [this.fresh.key.pubText]}))
  }

  sign(kind, own) {
    return signWith(next(this.state, kind, own, {at: this.env.now(), signer: this.key.signer}), this.key)
  }

  /**
   * Append `entry`, then read the log again; with no entry, retry the one
   * still pending. An entry stays pending until a read shows it: after a
   * lost response, or a read that failed (`appendOnce`).
   */
  async submit(entry) {
    const retry = entry === undefined
    if (!retry) this.pending = entry
    const landed = this.pending
    const {kind} = landed
    const read = await appendOnce(this.place.directory, this.identifier, landed, retry, () => (this.pending = null))
    this.pending = null
    this.landed = landed
    if (kind === "recover") this.key = this.fresh.key
    if (kind === "recover" || kind === "add_recovery") this.fresh = null
    Object.assign(this, read)
  }
}

/** The app's sign-in with a recovery code: the account it recovers, and the kid of the key this computer then holds on it. */
export async function signInWithCode(env, place, {known}, device, text) {
  const recovery = await Recovery.open(env, place, text)
  const listed = listedOf(recovery.state, [device.kid, ...known])
  if (!listed) await recovery.addDevice(device)
  return {identifier: recovery.identifier, kid: listed ?? device.kid}
}

export async function run(doc, env) {
  let place
  let app
  let device
  let request = null
  try {
    const params = new URLSearchParams(env.location.hash.slice(1))
    app = readAppSignIn(params, env.userAgent)
    if (app) device = await readDevice(params)
    else if (params.has("request")) request = readSigned(params.get("request"), env.now())
    place = await here(env)
  } catch (error) {
    tell(doc, "refused-text", error)
    only(doc, "refused")
    return
  }
  if (app) $(doc, "enter-title").textContent = doc.title = APP_TITLE
  only(doc, "enter")
  let recovery = null
  // What "I saved it" submits once a new code is shown.
  let afterSaved = null

  const draw = () => {
    const rows = listing(recovery).map((key) => keyRow(doc, key, (button) => act(button, () => recovery.removeKey(key.kid))))
    $(doc, "keys").replaceChildren(...rows)
    $(doc, "no-keys").hidden = rows.length > 0
    say(doc, "added-note", recovery.landed?.kind === "add_key" ? "Your passkey is added. It signs you in at every CYFR that admits you." : "")
    only(doc, "account")
  }

  const act = (button, action) =>
    attempt(doc, button, "account-error", async () => {
      $(doc, "retry").hidden = true
      try {
        await action()
      } catch (error) {
        if (error.reason === "stale_head") await recovery.reread().then(draw, () => {})
        $(doc, "retry").hidden = !recovery.pending
        throw error
      }
      draw()
    })

  const enter = $(doc, "enter-code")
  enter.addEventListener("click", () =>
    attempt(doc, enter, "enter-error", async () => {
      const text = $(doc, "code-input").value
      if (app) {
        endAppSignIn(doc, env, app, await signInWithCode(env, place, app, device, text))
      } else {
        recovery = await Recovery.open(env, place, text)
        if (request) await welcome()
        else draw()
      }
      $(doc, "code-input").value = ""
    })
  )

  const welcome = async () => {
    const signer = request.registry_request?.identifier
    if (signer && signer !== recovery.identifier) refuse("other_code")
    $(doc, "make-name").textContent = await recovery.name()
    for (const id of ["make-what", "added-what"]) showAsked(doc, id, request)
    only(doc, "make")
  }

  const go = $(doc, "continue")
  const goOn = () =>
    attempt(doc, go, "return-error", () =>
      goBack(request, env, () => sign(request, env, {identifier: recovery.identifier, key: recovery.landed.key}))
    )
  go.addEventListener("click", goOn)

  const make = $(doc, "make-passkey")
  make.addEventListener("click", async () => {
    await attempt(doc, make, "make-error", () => (recovery.pending ? recovery.submit() : recovery.addPasskey()))
    if (!recovery.landed) return
    only(doc, "added")
    if (request.purpose === "sign_in") await goOn()
  })

  const addPasskey = $(doc, "add-passkey")
  addPasskey.addEventListener("click", () => act(addPasskey, () => recovery.addPasskey()))

  const showCode = async (then) => {
    const code = await recovery.drawCode()
    drawCode(doc, $(doc, "code"), code)
    $(doc, "copy").textContent = "Copy"
    $(doc, "copy").onclick = () => copyCode($(doc, "copy"), code)
    afterSaved = then
    only(doc, "show-code")
  }
  const addCode = $(doc, "add-code")
  addCode.addEventListener("click", () => attempt(doc, addCode, "account-error", () => showCode(() => recovery.addCode())))
  const replace = $(doc, "replace")
  replace.addEventListener("click", () => attempt(doc, replace, "account-error", () => showCode(() => recovery.replace())))
  $(doc, "print").addEventListener("click", () => env.print())
  const saved = $(doc, "saved")
  saved.addEventListener("click", () => {
    $(doc, "code").replaceChildren()
    draw()
    act(saved, afterSaved)
  })

  const retry = $(doc, "retry")
  retry.addEventListener("click", () => act(retry, () => recovery.submit()))
}
