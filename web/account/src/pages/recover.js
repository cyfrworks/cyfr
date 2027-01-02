// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/recover#: an account changed with its recovery code (plan §7).
// The code is read into the account's identifier and recovery key, and the
// log, which must list that key, is read. What follows is what the page was
// opened for:
//
// - with `request=`, a CYFR's request the sign page sent along, which the
//   page names: a passkey is made in this browser, and that one alone, for
//   that account, answers the request, a sign-in at once, and a change
//   once the person presses for it, under what it signs. Once it runs out the
//   page says so by itself, and a passkey is added all the same, and said to
//   be, with the way back to the CYFR;
// - with `device=`, the CYFR app's request that the device page sent along: a
//   passkey is made in this browser, which then goes back there with it. Once
//   the app's request is over the page says so, and a passkey is added all the
//   same, and said to be, with the way back to begin the sign-in anew;
// - by itself, the account's own page: add a passkey, remove a key, add
//   another recovery code, or replace everything.
//
// Whoever has a passkey already gets from the request, either one, back to the
// page that asks for it, with that request.
//
// An account that a device's key changed takes nothing but the last: the page
// then offers that alone, whatever it was opened for, and the rest after it.
//
// Each change is made on the log as it is when the person asks for it, read
// again then: another tab or device may have changed the account meanwhile.
// A new code is shown and saved before the entry naming it is submitted.
// Every entry is signed by the recovery key and kept until it lands: a lost
// response sends the same bytes again, and `exists` is success. The keys
// stay in page memory and are dropped when the page closes.
//
// A new code the person has saved works only once its change is on the
// account. Until then the page says so and offers Try again; and while it
// offers that, for whatever change, it makes no other.

import {Refusal, refuse} from "../encoding.js"
import {Unreachable} from "../network.js"
import {MAX_RECOVERY, next, signWith} from "../identity.js"
import {codeFor, drawRecovery, readCode} from "../recovery.js"
import {remembered} from "../remembered.js"
import {appendOnce, here, listedPasskeys, listing, newPasskey, shownName, untilOver} from "./common.js"
import {goToDevice, isOver, readDevice, showWayToApp} from "./device.js"
import {goBack, readSigned, showAsked, sign} from "./sign.js"
import {named} from "../sign_in.js"
import {$, attempt, focusOn, copiesCode, drawCode, keyRow, only, say, showRows, showWayBack, stillWaits, tell} from "../view.js"

/** What is left to do where everything was replaced and a passkey was added. A computer that was lost is removed then by whoever could not do it before, as where it was their only one. */
const AGAIN = "Now sign in again on each computer, and confirm with it once for each CYFR. If a computer is gone for good and you have not removed it in your CYFR, do that as soon as you are in."

export class Recovery {
  /** The account a typed code recovers; throws `not_a_code`, `typo`, `code_replaced` or, where there is none, as before its person finished getting their @name, `code_of_none`. */
  static async open(env, place, text) {
    const {identifier, key} = await readCode(text)
    const recovery = new Recovery(env, place, identifier, key)
    await recovery.reread({mending: true}).catch((error) => {
      throw error.reason === "not_found" ? new Refusal("code_of_none") : error
    })
    return recovery
  }

  constructor(env, place, identifier, key) {
    Object.assign(this, {env, place, identifier, key, state: null, entries: null, spoiled: false, pending: null, landed: null, called: null})
  }

  /** The log as it is now, which must still list this code's key: throws `code_replaced`, and `spoiled` unless it is read to be mended. */
  async reread(mending) {
    const read = await this.place.directory.read(this.identifier, mending)
    if (!read.state.recovery.includes(this.key.pubText)) refuse("code_replaced")
    Object.assign(this, read)
  }

  /** How many passkeys came to the account since everything was replaced last, or null where it never was. The log says it, so the page does too when it is loaded again in between. */
  passkeysSinceReplaced() {
    const last = this.entries.map(({kind}) => kind).lastIndexOf("recover")
    if (last < 0) return null
    const [{keys}, ...after] = this.entries.slice(last)
    return [...keys, ...after.flatMap(({kind, key}) => (kind === "add_key" ? [key] : []))].filter(({kind}) => kind === "passkey").length
  }

  /** What a person calls the account (`shownName`), asked until the registry says it: it is its identifier meanwhile, which keeps nobody from their account. */
  async name() {
    this.called ??= await shownName(this.place, this.identifier).catch(() => null)
    return this.called ?? this.identifier
  }

  /**
   * A new passkey for the account, shown as its name. It replaces none that
   * the account lists: an authenticator that holds one refuses to make it
   * (`held_here`), since the old one would be gone there before the new one is
   * on the account, which it may never be. The log is
   * read before the passkey is made and again after its prompt, which a
   * person may leave waiting. One made and then refused is on no account:
   * `made_not_added` says so; one whose entry's outcome is unknown stays
   * pending.
   */
  async addPasskey() {
    await this.reread()
    const own = await newPasskey(this.env, this.identifier, await this.name(), listedPasskeys(this.state)).catch((error) => {
      throw error?.name === "InvalidStateError" ? new Refusal("held_here") : error
    })
    try {
      await this.reread()
      await this.submit(await this.sign("add_key", own))
    } catch (error) {
      if (this.pending) throw error
      refuse("made_not_added")
    }
  }

  /** A key removed, unless something else removed it meanwhile. */
  async removeKey(kid) {
    await this.reread()
    if (this.state.keys.some((key) => key.kid === kid)) await this.submit(await this.sign("remove_key", {kid}))
  }

  /** A new code and its key: the code is shown and saved before `addCode` or `replace` is given the key. */
  async drawCode() {
    const {secret, key} = await drawRecovery(this.env.random)
    const code = await codeFor(this.identifier, secret)
    secret.fill(0)
    return {code, key}
  }

  /** The log read again, which must have room for one more code: throws `codes_full`. */
  async roomForCode() {
    await this.reread()
    if (this.state.recovery.length >= MAX_RECOVERY) refuse("codes_full")
  }

  async addCode(key) {
    await this.roomForCode()
    return this.submit(await this.sign("add_recovery", {recovery: [...this.state.recovery, key.pubText]}))
  }

  /** Every key removed and the new code's `key` the only one: the account starts again from that code. */
  async replace(key) {
    await this.reread({mending: true})
    return this.submit(await this.sign("recover", {keys: [], recovery: [key.pubText]}), key)
  }

  sign(kind, own) {
    return signWith(next(this.state, kind, own, {at: this.env.now(), signer: this.key.signer}), this.key)
  }

  /**
   * Append `entry`, then read the log again; with no entry, retry the one
   * still pending. Once it lands, `key` signs what follows. An entry stays
   * pending until a read shows it: after a lost response, a read that
   * failed, or an append the directory did not look at (`appendOnce`).
   */
  async submit(entry, key = this.key) {
    const retry = entry === undefined
    if (!retry) this.pending = {entry, key}
    const landing = this.pending
    const read = await appendOnce(this.place.directory, this.identifier, landing.entry, retry, () => (this.pending = null))
    this.pending = null
    Object.assign(this, read, {landed: landing.entry, key: landing.key})
  }
}

export async function run(doc, env) {
  let place
  let app = null
  let request = null
  let change = null
  const params = new URLSearchParams(env.location.hash.slice(1))
  const device = params.get("device")
  try {
    if (device !== null) {
      app = await readDevice(device, env.now())
      if (isOver(app, env.now())) {
        showWayToApp(doc, app)
        refuse("sign_in_over")
      }
    }
    if (params.has("request")) {
      request = readSigned(params.get("request"), env.now())
      change = await named(request)
    }
    place = await here(env)
  } catch (error) {
    tell(doc, "refused-text", error, request)
    only(doc, "refused")
    return
  }
  only(doc, "enter")
  // Whether the passkey that the page was opened for is added, and said to be.
  let isAdded = false
  const addedLate = () => {
    say(doc, "over-note", "")
    only(doc, "added-late")
    $(doc, "start-again").className = "button primary"
  }
  // The request is over: what is done to the account here is not.
  const isLate =
    (app || request) &&
    untilOver(doc, env, app ? app.expiresAt : request.expires_at, () => {
      const isLeft = doc.activeElement === $(doc, "have-link")
      for (const id of ["make-for", "have-way"]) $(doc, id).hidden = true
      if (app) showWayToApp(doc, app)
      else showWayBack(doc, request)
      if (change) $(doc, "late-says").textContent = "This request timed out. Go back and try again:"
      if (isAdded) return addedLate()
      const [what, then] = app ? ["The sign-in in the CYFR app", "start again in the app"] : change ? ["This request", "go back and try again"] : ["The sign-in", "go back and sign in again"]
      say(doc, "over-note", `${what} timed out. You can still add a passkey here, then ${then}.`)
      // Adding a passkey is the page's own way on until it is added.
      $(doc, "start-again").className = "button"
      // The link that had the keyboard is gone: what is said of that has it.
      if (isLeft) focusOn($(doc, "over-note"))
    })
  let recovery = null
  // What "I saved it" submits once a new code is shown.
  let afterSaved = null
  // The change of a code the person saved, until it is on the account or refused.
  let unfinished = null
  const retry = $(doc, "retry")

  /** Asks, in place of the button, whether everything is to be replaced, or has the button there again. */
  const asksToReplace = (is) => {
    $(doc, "replace").hidden = is
    $(doc, "replacing").hidden = !is
  }

  /** The passkey added here last, or null where the account lists it no more. */
  const added = () => {
    const {landed, state} = recovery
    return landed?.kind === "add_key" && state.keys.some(({kid}) => kid === landed.key.kid) ? landed.key : null
  }

  /** Has what this browser remembers of the account follow its log. */
  const remembers = () => remembered(env.storage).follows(recovery.identifier, recovery.state.keys, added())

  const draw = () => {
    remembers()
    const rows = listing(recovery).map((key) => keyRow(doc, key, (button) => act(button, () => recovery.removeKey(key.kid))))
    $(doc, "no-keys").hidden = rows.length > 0
    showRows(doc, rows)
    const {kind} = recovery.landed ?? {}
    say(doc, "removed-note", kind === "remove_key" ? "Removed. Was your recovery code with it, on paper or in a file? Then whoever has it can still open your account: press Replace everything." : "")
    const since = recovery.passkeysSinceReplaced()
    const says = since === 1 ? `Your passkey is added. ${AGAIN}` : "Your passkey is added. Your recovery code still works."
    say(doc, "added-note", since === 0 ? "Everything is replaced. Your old recovery code opens nothing any more: throw it away. Now add a passkey." : kind === "add_key" ? says : "")
    asksToReplace(false)
    for (const id of ["listed", "adding", "codes"]) $(doc, id).hidden = recovery.spoiled
    say(doc, "spoiled", recovery.spoiled ? "This account was changed by a device alone, so it cannot be used as it is. Replace everything, and it can be used again." : "")
    only(doc, "account")
  }

  // What the page was opened for, once the account can be used.
  const goAhead = () => ((request || device !== null) && !recovery.spoiled ? welcome() : draw())

  // Whether a change is still to be tried again, which no other one overtakes:
  // then the page says what to press.
  const retryFirst = () => {
    if (retry.hidden) return false
    if (!stillWaits(doc, retry, "account-error")) say(doc, "account-error", "Press Try again first.")
    return true
  }

  const submits = (button, action) =>
    attempt(
      doc,
      button,
      "account-error",
      async () => {
        retry.hidden = true
        try {
          await action()
        } catch (error) {
          if (error.reason === "stale_head") await recovery.reread({mending: true}).then(draw, () => {})
          // A code's change not sent yet is asked again whole.
          const unsent = unfinished && (error instanceof Unreachable || error.reason === "rate_limited")
          retry.hidden = !recovery.pending && !unsent
          if (unfinished) {
            if (retry.hidden) unfinished = null
            say(doc, "code-note", unfinished ? "Keep both recovery codes until this is done. The new one may not work yet." : `Your new recovery code does not work.${error.reason === "codes_full" ? "" : " Make another."}`)
          }
          throw error
        }
        unfinished = null
        say(doc, "code-note", "")
        await goAhead()
      },
      () => (retry.hidden ? [button] : [retry, button])
    )
  const act = (button, action) => (retryFirst() ? undefined : submits(button, action))

  // On the way to the app whose code was typed is here, and nobody else that this
  // browser remembers, one that another tab signed in to since among them: the
  // device page would ask for that one's passkey.
  const forgetsOthers = () => app && remembered(env.storage).leaves(recovery.identifier)

  const enter = $(doc, "enter-code")
  enter.addEventListener("click", () =>
    attempt(doc, enter, "enter-error", async () => {
      const opened = await Recovery.open(env, place, $(doc, "code-input").value)
      // The app takes no other account's: nothing of that one is changed for it.
      if (app?.account && opened.identifier !== app.account) refuse("code_of_another", {name: await shownName(place, app.account).catch(() => null)})
      recovery = opened
      forgetsOthers()
      await goAhead()
      $(doc, "code-input").value = ""
    })
  )

  const welcome = async () => {
    remembers()
    $(doc, "make-name").textContent = await recovery.name()
    if (device !== null) $(doc, "make-what").textContent = "Sign in to the CYFR app"
    else for (const id of ["make-what", "added-what"]) showAsked(doc, id, request, change)
    $(doc, "have-link").setAttribute("href", request ? `sign#${params.get("request")}` : `device#${device}`)
    only(doc, "make")
  }

  // The page that asks for a passkey is told whose, where the account has one
  // alone. Of several nobody knows which is here, and the browser shows them all.
  $(doc, "have-link").addEventListener("click", () => {
    forgetsOthers()
    const passkeys = recovery.state.keys.filter(({kind}) => kind === "passkey")
    if (app && passkeys.length === 1) remembered(env.storage).expects({identifier: recovery.identifier, key: passkeys[0]})
  })

  const go = $(doc, "continue")
  const goOn = () =>
    attempt(doc, go, "return-error", async () => {
      try {
        await goBack(request, env, () => sign(request, env, {identifier: recovery.identifier, key: recovery.landed.key}))
      } catch (error) {
        if (!isLate()) throw error
      }
    })
  go.addEventListener("click", goOn)

  const make = $(doc, "make-passkey")
  make.addEventListener("click", async () => {
    await attempt(doc, make, "make-error", () => (recovery.pending ? recovery.submit() : recovery.addPasskey()))
    if (recovery.landed?.kind !== "add_key") return
    // The app's page asks for the one that was just made, whichever was used here before.
    if (app && added()) remembered(env.storage).keep({identifier: recovery.identifier, key: added()})
    else remembers()
    if (isLate()) return addedLate()
    if (app) return goToDevice(env, device)
    isAdded = true
    only(doc, "added")
    if (request.purpose === "sign_in") await goOn()
  })

  const addPasskey = $(doc, "add-passkey")
  addPasskey.addEventListener("click", () => act(addPasskey, () => recovery.addPasskey()))

  // `change` is given the key of the code shown here, whatever is drawn after.
  const showCode = async (change, old) => {
    const {code, key} = await recovery.drawCode()
    drawCode(doc, $(doc, "code"), code)
    // Every code of an account begins with what names the account (`recovery_code.js`).
    $(doc, "old-code").textContent = `${old} Both begin alike, since that part names your account. Tell them apart by how they end.`
    copiesCode($(doc, "copy"), code)
    afterSaved = () => change(key)
    only(doc, "show-code")
  }
  const addCode = $(doc, "add-code")
  addCode.addEventListener(
    "click",
    () =>
      retryFirst() ||
      attempt(doc, addCode, "account-error", async () => {
        await recovery.roomForCode()
        await showCode((key) => recovery.addCode(key), "Your old code keeps working.")
      })
  )
  const replace = $(doc, "replace")
  replace.addEventListener("click", () => {
    if (retryFirst()) return
    asksToReplace(true)
    // To what is only read: an Enter that is still held presses what has the focus.
    focusOn($(doc, "replacing-text"))
  })
  $(doc, "replace-no").addEventListener("click", () => {
    asksToReplace(false)
    replace.focus()
  })
  const yes = $(doc, "replace-yes")
  yes.addEventListener("click", () =>
    attempt(doc, yes, "account-error", () => showCode((key) => recovery.replace(key), "Keep your old code until this page says that everything is replaced."))
  )
  $(doc, "print").addEventListener("click", () => env.print())
  const saved = $(doc, "saved")
  saved.addEventListener("click", () => {
    $(doc, "code").replaceChildren()
    draw()
    unfinished = afterSaved
    submits(saved, unfinished)
  })

  retry.addEventListener("click", () => submits(retry, () => (recovery.pending ? recovery.submit() : unfinished())))
}
