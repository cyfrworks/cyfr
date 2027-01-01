// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// /account/new#name=&request=&device=: an account made in this browser, by a
// person who came by themselves or, with `request=`, from a CYFR's sign-in
// the sign page sent along. The CYFR waits a few minutes for its answer, and
// saving a recovery code may take longer, so the request's time stops nothing
// here: once the name is the account's, the page answers a request that still
// lasts, with the passkey just made and no other, and leads back from a late
// one to the CYFR, which asks anew, also where it runs out while somebody only
// looks at the page. Either way it names the CYFR first: the
// link here may be anybody's. With `device=`, the CYFR app's request that the
// device page sent along, the browser goes back there with it once the name is
// the account's, or, where the app takes no answer any more, its person is led
// back to the app to begin again.
//
// The order: the name is checked at the registry and the policy, when the
// registry names one, accepted by a checkbox beside its terms, drawn in the
// page from `policy.url` (`showTerms`); "That's me" draws
// the recovery secret, signs the genesis with its key, creates the passkey
// and signs, with the recovery key, its `add_key`, the `policy.accept` of
// the version the person accepted and the `handle.claim`, holding all four
// in page memory, and then the code is shown; "I saved it" keeps them in
// localStorage (`attempts.js`) before anything is sent, and submits in
// order: register, append, then the name. The passkey comes before the
// code, so a browser that cannot make a usable one fails before the person
// has saved anything. Register and append resend the same bytes after
// a lost response, and the directory's `exists` is success. A registry
// request is sent at most once, since its nonce is spent once: one sent
// before, or past its expiry, is signed again with the same body, so a
// resume never accepts a version the person did not; a newer version the
// registry asks for is asked of the person again. A request refused as one too
// many is not sent again before the time the server gave, by this page, loaded
// again or not, or by another tab. The name step reads the
// handle first, so a claim whose response was lost is reconciled: ours is
// done, another's asks for a new name, free signs a fresh claim. A name that
// the registry refuses, as it does one that is reserved only once it is
// claimed, asks for a new one too. But an account that has a name by then,
// claimed in another tab, is done with that one. The recovery key stays in page memory until the name is
// reconciled; a resume in a new tab asks for the code to re-derive it.
// The account never depends on the name. A tab closed before "I saved it"
// sent nothing, and its account can never be: what it was made with is gone. So
// the browser asks before it leaves the page then. The passkey stays in the
// browser's passkey store, on no account, and this browser noted it: the page
// opened again says so, and has the browser delete it where it can
// (`unfinished.js`).

import {Refusal, b64, refuse} from "../encoding.js"
import {genesis, identifier as identifierOf, next, passkeyAdded, signWith, userId, walk} from "../identity.js"
import {attempts} from "../attempts.js"
import {remembered} from "../remembered.js"
import {codeFor, drawRecovery, readCode} from "../recovery.js"
import {compose, isHandle, signWith as signRequest} from "../registry.js"
import {here, showAccount, untilOver} from "./common.js"
import {goToDevice, isOver, readDevice, showWayToApp} from "./device.js"
import {goBack, showAsked, sign} from "./sign.js"
import {markdown} from "../markdown.js"
import {readConfig, readTerms} from "../network.js"
import {parseFragment, readRequest} from "../sign_in.js"
import {unfinished} from "../unfinished.js"
import {$, attempt, copiesCode, drawCode, focusOn, LONGEST_HOLD_S, holdFor, only, say, showWayBack, stillWaits, tell, words} from "../view.js"

const STEPS = ["register", "append", "name", "done"]

// What the registry refuses a name for, as the page says it: the account
// stands, and its person chooses another name for it.
const NAME_REFUSED = {handle_taken: "name_taken", handle_reserved: "name_reserved", handle_invalid: "name_invalid"}
const isNameRefused = (error) => error instanceof Refusal && Object.values(NAME_REFUSED).includes(error.reason)

// The two places the page asks for the terms: when the account is made,
// and when the registry asks again after they changed.
const TERMS = {box: "terms", link: "policy-link", version: "policy-version"}
const TERMS_AGAIN = {box: "terms-again", link: "policy-again-link", version: "policy-again-version"}

/**
 * The terms `policy.url` serves drawn into the box `ids.box`, the link
 * `ids.link` renamed to their title, and the version accepted, which is
 * `policy.version`, beside them. Until they arrive, and if they never do,
 * the link opens `policy.url`.
 */
async function showTerms(doc, env, policy, ids) {
  const link = $(doc, ids.link)
  const box = $(doc, ids.box)
  link.href = policy.url
  // A version ends in its text's SHA-256, whose first 8 digits are enough to see.
  $(doc, ids.version).textContent = `, version ${policy.version.replace(/(-[0-9a-f]{8})[0-9a-f]{56}$/, "$1")}`
  box.hidden = true
  try {
    const {title, markdown: text} = await readTerms(policy.url, env.fetch)
    box.replaceChildren(...markdown(doc, text))
    box.hidden = false
    link.textContent = title
    link.removeAttribute("href")
  } catch (_error) {
    // The link to policy.url stays.
  }
}

/** The name `typed` spells, as a registry holds it: throws `name_empty` or `name_invalid`. */
function readName(typed) {
  const name = typed.trim().toLowerCase()
  if (!name) refuse("name_empty")
  return isHandle(name) ? name : refuse("name_invalid")
}

export class Creation {
  /** A creation at this page's directory. */
  static async open(env) {
    return new Creation(env, await here(env))
  }

  constructor(env, {config, directory, registry}) {
    this.env = env
    this.config = config
    this.directory = directory
    this.registry = registry
    this.attempts = attempts(env.storage, env.now)
    this.unfinished = unfinished(env)
    this.key = null
    this.attempt = null
    /** Tells this browser's other pages that this one goes on with the account no more (`begins`). */
    this.ends = () => {}
    /** Whether a passkey is made whose code nobody said they saved. */
    this.isUnsaved = false
  }

  /** The name `typed`, which can be claimed: throws as `readName` does, or `name_taken`. */
  async check(typed) {
    const name = readName(typed)
    const found = await this.registry.handle(name)
    if (found.answer) refuse("name_taken")
    if (found.error !== "handle_not_found") refuse(found.error)
    return name
  }

  /**
   * "That's me": draw the recovery secret, sign the genesis with
   * its key, create the passkey and sign its `add_key` and the two registry
   * requests, all held in memory, and resolve to the code to show. A
   * passkey the browser cannot make, or hands over without its key, rejects
   * here, before the code exists on screen, and leaves nothing behind. One
   * that is made is noted at once.
   */
  async begin(name) {
    const {secret, key} = await drawRecovery(this.env.random)
    try {
      const first = await signWith(genesis({directory: this.config.directory, recovery: [key.pubText], at: this.env.now(), signer: key.signer}), key)
      const identifier = await identifierOf(first)
      const accepted = this.config.policy?.version ?? null
      this.ends = this.unfinished.begins(identifier)
      const {credentialId, pub, aaguid} = await this.env.passkeys.create({userId: userId(identifier), name: `@${name}`, challenge: this.env.random(32)})
      this.attempts.note({identifier, credential_id: b64(credentialId), name})
      const {state} = await walk([first])
      const entry = next(state, "add_key", await passkeyAdded({pub, credentialId, aaguid}), {at: this.env.now(), signer: key.signer})
      this.key = key
      this.attempt = {identifier, name, accepted, genesis: first, created_at: this.env.now()}
      this.attempt = {
        ...this.attempt,
        add_key: await signWith(entry, key),
        accept: accepted === null ? null : await this.signed("policy.accept", {policy_version: accepted}),
        claim: await this.signed("handle.claim", {handle: name}),
        step: "register"
      }
      const code = await codeFor(identifier, secret)
      this.isUnsaved = true
      return code
    } catch (error) {
      this.leave()
      throw error
    } finally {
      secret.fill(0)
    }
  }

  /** "I saved it": keep the attempt in this browser; it is sent next. */
  savedCode() {
    this.isUnsaved = false
    this.attempts.save(this.attempt)
    this.attempts.forget(this.attempt.identifier)
  }

  /** Nobody goes on with the account here: what it is made with is gone from this page. */
  leave() {
    Object.assign(this, {key: null, attempt: null, isUnsaved: false})
    this.ends()
  }

  /** Continue the first of the attempts `kept` in this browser whose code the person typed. */
  async resume(kept, text) {
    const {identifier, key} = await readCode(text)
    const attempt = kept.find((one) => one.identifier === identifier) ?? refuse("other_code")
    this.ends()
    this.ends = this.unfinished.begins(identifier)
    this.key = key
    this.attempt = attempt
  }

  /** A new name for an account whose name the registry refused; its claim is signed when sent. */
  rename(name) {
    this.keep({name, claim: null})
  }

  /** The person accepted the policy this page's configuration names now, the registry having asked for it. */
  acceptPolicy() {
    this.keep({accepted: this.config.policy.version, accept: null})
  }

  /** The account made and its passkey, as `sign` takes them: no other the browser holds may answer for it. */
  made() {
    const {identifier, add_key: {key}} = this.attempt
    return {identifier, key}
  }

  keep(fields) {
    this.attempt = {...this.attempt, ...fields}
    this.attempts.save(this.attempt)
  }

  /** Submit from the step reached, saving each step as it completes; resolves once the name is the account's. */
  async submit() {
    while (this.attempt.step !== "done") {
      await this[this.attempt.step]()
      this.attempt = {...this.attempt, step: STEPS[STEPS.indexOf(this.attempt.step) + 1]}
      if (this.attempt.step === "done") this.attempts.remove(this.attempt.identifier)
      else this.attempts.save(this.attempt)
    }
    this.key = null
  }

  async register() {
    await this.asks("register", () => this.directory.register(this.attempt.genesis))
  }

  async append() {
    await this.asks("append", () => this.directory.append(this.attempt.identifier, this.attempt.add_key))
  }

  // Send the attempt's request `what`, unless the server said to wait and that
  // is not over: then what is left of it is refused here. A wait longer than
  // the page holds a button for is not kept, nor one a changed clock makes so.
  async asks(what, send) {
    const {identifier, waits = {}} = this.attempt
    const left = Math.max(waits[what] ?? 0, this.attempts.waits(identifier)[what] ?? 0) - this.env.now()
    if (left > 0 && left <= LONGEST_HOLD_S * 1000) refuse("rate_limited", {wait: Math.ceil(left / 1000)})
    try {
      return await send()
    } catch (error) {
      const wait = error.reason === "rate_limited" ? error.detail.wait : undefined
      if (wait <= LONGEST_HOLD_S) this.keep({waits: {...this.attempt.waits, [what]: this.env.now() + wait * 1000}})
      throw error
    }
  }

  async name() {
    const {identifier, name} = this.attempt
    const found = await this.asks("lookup", () => this.registry.handle(name))
    if (found.answer) {
      if (found.answer.identifier === identifier) return
      return this.claimed("name_taken")
    }
    if (found.error !== "handle_not_found") refuse(found.error)
    const {accepted, accept} = this.attempt
    try {
      if (accepted !== null && !accept?.done) {
        await this.asks("accept", () => this.send("accept", "policy.accept", {policy_version: accepted}))
        this.keep({accept: {...this.attempt.accept, done: true}})
      }
      await this.asks("claim", () => this.send("claim", "handle.claim", {handle: name}))
    } catch (error) {
      if (error instanceof Refusal && error.reason === "has_other_handle") return this.claimed(error.reason)
      if (error instanceof Refusal && Object.hasOwn(NAME_REFUSED, error.reason)) return this.claimed(NAME_REFUSED[error.reason])
      if (error instanceof Refusal && error.reason === "policy_required") {
        // The terms this page showed are no longer the current ones: the ones
        // to show next are read anew.
        this.config = {...this.config, policy: (await readConfig(this.env.origin, this.env.fetch)).policy}
        refuse("policy_changed")
      }
      throw error
    }
  }

  // The account goes on with the name it has: another tab finished this attempt
  // with another one. An account with none is refused for `reason`.
  async claimed(reason) {
    const {answer, error} = await this.asks("lookup", () => this.registry.nameOf(this.attempt.identifier))
    if (!answer) refuse(error === "handle_not_found" ? reason : error)
    this.keep({name: answer.handle})
  }

  // Send the kept request `field` once: it is marked sent, and saved,
  // before it goes, and one sent before or past its expiry is signed again
  // with the same body.
  async send(field, operation, body) {
    let kept = this.attempt[field]
    if (!kept || kept.sent || this.env.now() >= kept.expires_at) kept = await this.signed(operation, body)
    this.keep({[field]: {...kept, sent: true}})
    return this.registry.send(operation, kept.bytes)
  }

  // A registry request signed by the recovery key: the bytes sent and when they expire.
  async signed(operation, body) {
    const request = compose({
      registry: this.registry.host,
      operation,
      identifier: this.attempt.identifier,
      signer: this.key.signer,
      nonce: this.env.random(16),
      now: this.env.now(),
      body
    })
    return {bytes: await signRequest(request, this.key), expires_at: request.expires_at}
  }
}

export async function run(doc, env) {
  const params = new URLSearchParams(env.location.hash.slice(1))
  const device = params.get("device")
  let app = null
  let request = null
  let creation
  try {
    if (device !== null) app = await readDevice(device, env.now())
    if (params.get("request")) request = readRequest(parseFragment(params.get("request")))
    if (request && request.purpose !== "sign_in") refuse("bad_link")
    creation = await Creation.open(env)
  } catch (error) {
    tell(doc, "refused-text", error)
    only(doc, "refused")
    return
  }

  const nameInput = $(doc, "name")
  nameInput.value = params.get("name") ?? ""
  const {policy} = creation.config
  const accept = $(doc, "accept")
  if (policy) showTerms(doc, env, policy, TERMS)
  else $(doc, "acceptance").hidden = true
  const create = $(doc, "create")
  const ready = () => {
    const accepted = accept.checked || !policy
    const missing = !nameInput.value.trim() ? "Type your @name to go on." : accepted ? "" : "Accept the terms to go on."
    say(doc, "create-waits", missing)
    create.disabled = missing !== ""
  }
  nameInput.addEventListener("input", ready)
  accept.addEventListener("change", ready)
  ready()

  if (request) {
    showAsked(doc, "return-what", request)
    $(doc, "continue").textContent = `Open ${request.audience}`
  }
  // Whether the request's time is over, once the name is the account's.
  let isReturnOver = () => false
  // The name is the account's: the page's address is from here on the one its
  // new passkey is used at, so that loaded again it makes no second account.
  const finish = () => {
    const account = {...creation.made(), called: `@${creation.attempt.name}`}
    remembered(env.storage).keep(account)
    if (app && !isOver(app, env.now())) return goToDevice(env, device)
    env.readdress(request ? `sign#${params.get("request")}` : "devices")
    const ends = (section) => {
      showAccount(doc, section, account)
      only(doc, section)
    }
    if (app) {
      showWayToApp(doc, app)
      return ends("done-late")
    }
    if (!request) return ends("done")
    isReturnOver = untilOver(doc, env, request.expires_at, () => {
      showWayBack(doc, request)
      ends("done-late")
    })
    if (!isReturnOver()) ends("done-return")
  }

  // The box for terms that changed is empty each time they are shown, and the
  // button waits for it.
  const acceptAgain = $(doc, "accept-again")
  const again = $(doc, "policy-again-submit")
  const readyAgain = () => (again.disabled = !acceptAgain.checked)
  const askAgain = () => {
    acceptAgain.checked = false
    readyAgain()
  }
  acceptAgain.addEventListener("change", readyAgain)
  askAgain()

  const retry = $(doc, "retry")
  const proceed = async () => {
    only(doc, "working")
    say(doc, "working-error", "")
    retry.hidden = true
    try {
      await creation.submit()
      finish()
    } catch (error) {
      if (isNameRefused(error)) {
        say(doc, "rename-why", words(error))
        $(doc, "rename-name").value = ""
        only(doc, "rename")
        return
      }
      if (error instanceof Refusal && error.reason === "policy_changed" && creation.config.policy) {
        showTerms(doc, env, creation.config.policy, TERMS_AGAIN)
        askAgain()
        only(doc, "policy-again")
        return
      }
      say(doc, "working-error", words(error))
      retry.hidden = false
      holdFor(doc, [retry], "working-error", error)
      focusOn($(doc, "working-error"))
    }
  }

  // One that was made here before for nothing is told of beside what makes the next.
  creation.unfinished.untold(creation.directory).then((names) => {
    if (names.length === 0) return
    const called = [...new Set(names)].map((name) => `@${name}`).join(" and ")
    say(doc, "unfinished-note", `You did not finish getting ${called}, so the passkey made for it opens nothing. If your password manager still has it, delete it there first.`)
  })
  const kept = creation.attempts.list()
  if (kept.length > 0) {
    $(doc, "resume-name").textContent = kept.map(({name}) => `@${name}`).join(" or ")
    only(doc, "resume")
  } else {
    only(doc, "choose")
  }

  const resume = $(doc, "resume-continue")
  resume.addEventListener("click", () =>
    attempt(doc, resume, "resume-error", async () => {
      // As another tab left them by now, and then as they were: one that is finished there is kept no more.
      await creation.resume([...creation.attempts.list(), ...kept], $(doc, "resume-code").value)
      $(doc, "resume-code").value = ""
      await proceed()
    })
  )
  $(doc, "resume-new").addEventListener("click", () => only(doc, "choose"))

  create.addEventListener("click", () =>
    attempt(doc, create, "choose-error", async () => {
      const name = await creation.check(nameInput.value)
      const code = await creation.begin(name)
      drawCode(doc, $(doc, "code"), code)
      copiesCode($(doc, "copy"), code)
      env.asksToLeave(true)
      only(doc, "show-code")
    })
  )
  env.leaving(() => {
    if (!creation.isUnsaved) return
    creation.leave()
    $(doc, "code").replaceChildren()
    copiesCode($(doc, "copy"))
    env.anewAfter()
  })
  $(doc, "print").addEventListener("click", () => env.print())
  const saved = $(doc, "saved")
  saved.addEventListener("click", () =>
    attempt(doc, saved, "code-error", async () => {
      creation.savedCode()
      env.asksToLeave(false)
      $(doc, "code").replaceChildren()
      await proceed()
    })
  )
  retry.addEventListener("click", () => (stillWaits(doc, retry, "working-error") ? undefined : proceed()))

  const rename = $(doc, "rename-submit")
  rename.addEventListener("click", () =>
    attempt(doc, rename, "rename-error", async () => {
      creation.rename(await creation.asks("lookup", () => creation.check($(doc, "rename-name").value)))
      await proceed()
    })
  )

  again.addEventListener("click", () =>
    attempt(doc, again, "policy-again-error", async () => {
      if (!acceptAgain.checked) return
      creation.acceptPolicy()
      await proceed()
    })
  )

  const go = $(doc, "continue")
  go.addEventListener("click", () =>
    attempt(doc, go, "return-error", async () => {
      try {
        await goBack(request, env, () => sign(request, env, creation.made()))
      } catch (error) {
        if (!isReturnOver()) throw error
      }
    })
  )
}
