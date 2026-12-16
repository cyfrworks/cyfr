// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The app's account window (../README.md), on the proofs' shared entry
// (../lib.js): the account service's own page, which signs the app in once,
// by a recovery code or by a passkey. cyfr on Linux opens it for a recovery
// code alone; its page for a passkey, which cyfr opens on macOS and Windows,
// is the other address that window may load, so the proof goes on to it
// there, and gives the window a virtual authenticator (CDP through its own
// `webContents.debugger`) in place of this computer's own. A passkey a
// browser makes is approved here too, in the device's own window.

import {net} from "electron"

import {accountAndSetup, accountAt, accountWindow, connectTo, makeAccount, prismAt, signInByCode, signInPage, signOut, signedIn, toDevices, wayTo} from "../account.js"
import {DIRECTORY, HOME, LOOPBACK, NAME, accountShown, answerWith, appWindows, arm, atDevice, authenticator, childOfFrame, client, content,
  decisions, fault, fromApp, history, inputs, js, judged, literal, load, passkeys, questions, rail, row, rows, run, section, seen, submit,
  waitFor} from "../lib.js"

const OTHER = "desk-b"
const X_HOST = new URL(HOME).hostname
const DIR_HOST = new URL(DIRECTORY).hostname
const AGENT = "CYFR-App/1"
const UNUSED = "The passkey was not used. Try again."
const NOT_OPENED = "The sign-in window could not open the account service's page. Check this computer's connection, then try again."

// Window `w` given a fresh virtual authenticator holding `credentials`, and
// the focus a ceremony needs; an authenticator lives in the page it was
// added to.
let armed = null
async function armWindow(w, credentials) {
  w.show()
  w.focus()
  w.webContents.focus()
  const cdp = w.webContents.debugger
  if (!cdp.isAttached()) cdp.attach("1.3")
  if (armed) await cdp.sendCommand("WebAuthn.removeVirtualAuthenticator", {authenticatorId: armed}).catch(() => {})
  await cdp.sendCommand("WebAuthn.enable", {enableUI: false})
  armed = (await cdp.sendCommand("WebAuthn.addVirtualAuthenticator", {options: {protocol: "ctap2", transport: "internal",
    hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true}})).authenticatorId
  for (const credential of credentials) await cdp.sendCommand("WebAuthn.addCredential", {authenticatorId: armed, credential})
}

// The codes of the keys @NAME's account's log adds: a key's code is the
// first 16 hex digits of its kid.
async function addedKeys() {
  const get = async (at) => {
    const r = await net.fetch(DIRECTORY + at, {cache: "no-store"})
    if (r.status !== 200) throw new Error("the directory answered " + r.status)
    return r.json()
  }
  const {identifier} = await get(`/v1/handles/${NAME}`)
  const codes = []
  for (let after = null; ;) {
    const page = await get(`/directory/v1/${identifier}${after === null ? "" : `?after=${after}`}`)
    for (const entry of page.entries) if (entry.kind === "add_key") codes.push(entry.key.kid.replace("sha256:", "").slice(0, 16))
    if (page.next === null || page.next === undefined) return codes
    after = page.next
  }
}

// The account window for the recovery code, opened again with the
// passphrase this computer showed.
async function open(passphrase) {
  const w = await signInPage()
  await js(w.webContents, `document.querySelector('a[href="/?way=recovery"]').click(); 1`)
  await waitFor(() => js(w.webContents, `!!document.querySelector('form[action="/window"]')`), "the recovery code's page")
  await submit(w.webContents, "/window", {secret: passphrase, again: passphrase})
  return accountAt(["enter"])
}

// The account window `a` sent to `url` by its own page: whether main ended
// the opening, closing the window, with nobody signed in and the sign-in,
// shown anew, saying so.
async function ends(a, url) {
  await js(a.webContents, `location.href = ${literal(url)}; 1`)
  const closed = await waitFor(() => !accountWindow(), "the account window closed by main", 20_000).catch(() => false)
  const told = await waitFor(async () => {
    const w = await signInPage()
    return (await js(w.webContents, `document.querySelector(".notice")?.textContent.trim()`)) === NOT_OPENED
  }, "the sign-in saying the window did not open its page", 20_000).catch(() => false)
  return closed === true && told === true && !rail()
}

// A frame of `url` made in the account window `a`'s page: whether the engine
// reports main's own policy (frame-src 'none') refusing it, beside and apart
// from the account service's.
async function frameRefused(a, url) {
  await js(a.webContents, `(() => { window.proofRefused = []
    addEventListener("securitypolicyviolation", (e) => proofRefused.push({policy: e.originalPolicy, directive: e.effectiveDirective,
      blocked: e.blockedURI, disposition: e.disposition}))
    const f = document.createElement("iframe"); f.src = ${literal(url)}; document.body.appendChild(f); return 1 })()`)
  return waitFor(async () => (await js(a.webContents, "window.proofRefused")).some((r) => r.policy === "frame-src 'none'" &&
    r.directive === "frame-src" && r.disposition === "enforce" && r.blocked === url), "main's refusal of the frame's load", 20_000).catch(() => false)
}

// The account page's passkey button in `a`, pressed, and the error it shows.
const press = (a) => js(a.webContents, `document.querySelector("#app-passkey").click(); 1`)
const refusal = (a) => waitFor(() => js(a.webContents, `(() => { const e = document.querySelector("#app-error"); return e.hidden ? null : e.textContent.trim() || null })()`),
  "the page's refusal")

async function accountPhase() {
  // @desk-a made, with the CYFR set up, and @desk-b, on the second client,
  // whose passkeys the app's window is given as a person's own computer
  // keeps them.
  const {second, recovery} = await accountAndSetup(inputs)
  const ours = [...passkeys.values()]
  await makeAccount(second, OTHER)
  const theirs = [...passkeys.values()].filter((c) => !ours.some((o) => o.credentialId === c.credentialId))

  // unavailable: with the account service unreachable no window opens, and
  // the sign-in says so; asked again once it answers, the window opens.
  const {w, passphrase} = await wayTo("recovery")
  let told, none
  await fault(DIR_HOST, "down")
  try {
    await submit(w.webContents, "/window", {secret: passphrase, again: passphrase})
    told = await waitFor(() => js(w.webContents, `document.querySelector(".notice")?.textContent.trim() || null`), "what the sign-in says")
    none = !accountWindow()
  } finally {
    await fault(DIR_HOST, "none")
  }
  await submit(w.webContents, "/window", {secret: passphrase, again: passphrase})
  let a = await accountAt(["enter"])
  row("unavailable", told === `The account service could not be reached at ${DIRECTORY} from this computer. Check its connection, then try again.` && none,
    "with the account service unreachable no window opens and the sign-in says so; once it answers, the same press opens it", {told, none})

  // window: the window shows the account service's own page for a recovery
  // code, opened with the app's fragment, as the app and no other window is.
  const at = new URL(a.webContents.getURL())
  const heading = await js(a.webContents, `[...document.querySelectorAll("section")].find((s) => !s.hidden).querySelector("h1").textContent.trim()`)
  const agents = {window: a.webContents.getUserAgent().includes(AGENT), content: content().webContents.getUserAgent().includes(AGENT)}
  row("window", at.origin + at.pathname === DIRECTORY + "/account/recover" && at.hash.startsWith("#app=1&attempt=") && childOfFrame(a) &&
    agents.window && !agents.content, "the recovery code is typed at the account service's own page, in a window over the app's that alone names the app",
  {at: at.origin + at.pathname, heading, agents})

  // held: that window shows this opening's page alone. A frame there loads
  // nothing and ends nothing; the CYFR's page, by a navigation or a
  // redirect, the account service's own page outside its account pages, and
  // the same page for another attempt each end the opening, closing it.
  const frameURL = DIRECTORY + "/account/devices"
  const [xFrom, dirFrom] = [(await seen(X_HOST)).length, (await seen(DIR_HOST)).length]
  const held = {frame: await frameRefused(a, frameURL), stays: !!accountWindow()}
  held.home = await ends(a, HOME + "/")
  a = await open(passphrase)
  await fault(DIR_HOST, "redirect", {from: "/account/add", to: HOME + "/"})
  const id = a.webContents.id
  try {
    held.redirect = await ends(a, DIRECTORY + "/account/add" + new URL(a.webContents.getURL()).hash) &&
      decisions.some((d) => d.window === id && d.name === "will-redirect" && d.url.split("#")[0] === HOME + "/" && d.prevented)
  } finally {
    await fault(DIR_HOST, "none")
  }
  a = await open(passphrase)
  held.service = await ends(a, DIRECTORY + "/")
  a = await open(passphrase)
  const fragment = new URL(a.webContents.getURL()).hash
  held.attempt = await ends(a, DIRECTORY + "/account/recover" + fragment.replace(/attempt=[^&]+/, "attempt=" + "A".repeat(43)))
  const reached = [...(await seen(X_HOST)).slice(xFrom).filter(fromApp), ...(await seen(DIR_HOST)).slice(dirFrom).filter((r) =>
    ["/account/devices", "/"].includes(r.path) && fromApp(r))].map((r) => `${r.host}${r.path}`)
  row("held", Object.values(held).every((v) => v === true) && reached.length === 0,
    "the account window loads this opening's own page and nothing else: the CYFR's page, the account service's other pages and another attempt each close it",
    {held, reached})

  // no_passkey: at the page for a passkey, with none on this computer, the
  // page says so and offers to try again or the recovery code, nothing else.
  a = await open(passphrase)
  await js(a.webContents, `location.href = ${literal(DIRECTORY + "/account/add" + new URL(a.webContents.getURL()).hash)}; 1`)
  await section(a.webContents, ["app"])
  await armWindow(a, [])
  await press(a)
  const said = await refusal(a)
  const offers = await js(a.webContents, `[...document.querySelectorAll("#app button, #app a")].filter((b) => !b.hidden).map((b) => b.textContent.trim())`)
  row("no_passkey", said === UNUSED && offers.join() === "Try again,Use your recovery code" && !!accountWindow(),
    "with no passkey on this computer the page says so, and offers to try again or the recovery code", {said, offers})

  // choose_account: with two accounts' passkeys the app asks which; Cancel
  // signs no one in.
  await armWindow(a, [...ours, ...theirs])
  answerWith("Cancel")
  await js(a.webContents, `document.querySelector("#app-error").hidden = true; 1`)
  await press(a)
  const cancelled = await refusal(a)
  const asked = questions.at(-1)
  row("choose_account", asked.message === "Sign in as" && asked.buttons.slice().sort().join() === `@${NAME},@${OTHER},Cancel` && cancelled === UNUSED && !rail(),
    "with two accounts' passkeys the app asks which, and Cancel signs no one in", {asked, cancelled})

  // passkey: @desk-a chosen, its passkey adds this computer's key to the
  // account and signs the app in as @desk-a; the CYFR then opens by that
  // key, nothing asked.
  const before = await addedKeys()
  answerWith(`@${NAME}`)
  await press(a)
  await signedIn()
  const after = await addedKeys()
  const from = history.length
  let prism = await connectTo()
  row("passkey", await accountShown() === `@${NAME}` && after.length === before.length + 1 && !accountWindow() &&
    !history.slice(from).some((url) => atDevice(url) && !url.startsWith(LOOPBACK + "/rail/")),
  "a passkey adds this computer's key to its account and signs the app in as it, and the CYFR opens with nothing more asked",
  {account: await accountShown(), added: after.length - before.length})

  // matched_code: a browser with no passkey makes one and asks for it to be
  // approved: Devices in the app and the device's own window show the code
  // that browser shows, and with the passphrase the passkey is on the
  // account: its log, without that key before, then holds it. That window
  // saying so, or closing, is no evidence of it.
  await client.webContents.session.clearStorageData()
  await load(second, HOME + "/login")
  await waitFor(() => js(second, `!!document.querySelector(".phx-connected") && !!document.querySelector('[data-test="sign-in"]')`), "Sign in with your @name")
  await js(second, `document.querySelector('[data-test="sign-in"]').click(); 1`)
  await waitFor(() => new URL(second.getURL()).pathname === "/account/sign", "the sign page")
  await arm()
  await client.webContents.debugger.sendCommand("WebAuthn.clearCredentials", {authenticatorId: authenticator})
  await section(second, ["ask"])
  await js(second, `document.querySelector("#use-passkey").click(); 1`)
  await waitFor(() => js(second, `!document.querySelector("#offer-way").hidden`), "the offer to make a passkey")
  await js(second, `document.querySelector("#offer-start").click(); 1`)
  await section(second, ["offer"])
  await js(second, `document.querySelector("#offer-name").value = ${literal(NAME)}; document.querySelector("#offer-make").click(); 1`)
  const waiting = await waitFor(() => second.getURL().startsWith(HOME + "/login") &&
    js(second, `document.querySelector('[data-test="passkey-code"]')?.textContent.trim() || null`), "the code to approve")
  const listedBefore = await addedKeys()
  await toDevices(prism)
  const listed = await waitFor(() => js(prism.webContents, `document.querySelector('[data-test="pairing-waiting-code"]')?.textContent.trim() || null`),
    "the passkey waiting in Devices")
  // A card's buttons take no press until a moment after it is drawn
  // (system_layer/state.js): a script's click waits until it is pressable.
  await waitFor(() => js(prism.webContents, `!!document.querySelector('[data-test="pairing-approve"]:not([aria-disabled="true"])')`), "Approve pressable")
  await js(prism.webContents, `document.querySelector('[data-test="pairing-approve"]').click(); 1`)
  const approve = await waitFor(() => appWindows().find((x) => childOfFrame(x) && x.webContents.getURL().startsWith(LOOPBACK + "/passkey")),
    "the device's approval window")
  await waitFor(() => js(approve.webContents, `!!document.querySelector('form[action="/passkey/decide"]')`), "the approval page")
  const shownThere = await js(approve.webContents, `document.querySelector("p.code")?.textContent.trim() || null`)
  await submit(approve.webContents, "/passkey/decide", {secret: passphrase}, 'button[value="approve"]')
  const added = await waitFor(async () => (await addedKeys()).includes(waiting), "the passkey in the account's log", 20_000).catch(() => false)
  row("matched_code", listed === waiting && shownThere === waiting && !listedBefore.includes(waiting) && added,
    "a browser's passkey is approved here: the app and the device's own window show the browser's code, and with the passphrase it is on the account",
    {waiting, listed, shownThere, before: listedBefore.includes(waiting), added})

  // recovery: signed out, the recovery code typed in the window signs in
  // the same account with a key made fresh under new words. Its CYFR is
  // listed as before and opens by itself, nothing more asked.
  await signOut()
  const keysBefore = await addedKeys()
  await judged("recovery", "the recovery code signs the app in with a key made fresh, and the account's CYFR is there and opens by itself with nothing more asked", async () => {
    const words = await signInByCode(recovery)
    const start = history.length
    prism = await prismAt()
    const kept = await rows()
    const now = await addedKeys()
    return [words !== passphrase && now.length === keysBefore.length + 1 && kept.length === 1 && kept[0].cyfr === HOME && kept[0].open &&
      !history.slice(start).some((url) => atDevice(url) && !url.startsWith(LOOPBACK + "/rail/")), {kept, added: now.length - keysBefore.length}]
  })

  // named_alone: in the whole launch the app's name in a user agent reached
  // the account service alone, and its pages and their own reads there.
  const [atX, atDir] = [(await seen(X_HOST)).filter((r) => r.agent?.includes(AGENT)), (await seen(DIR_HOST)).filter((r) => r.agent?.includes(AGENT))]
  const places = [...new Set(atDir.map((r) => r.path.split("/")[1]))].sort()
  row("named_alone", atX.length === 0 && atDir.some((r) => r.path === "/account/recover") && places.every((p) => [".well-known", "account", "directory", "v1", "favicon.ico"].includes(p)),
    "only the account window names the app, and only to the account service", {atX: atX.length, places})
}

run("account", {account: accountPhase})
