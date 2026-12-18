// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The app's sign-in by a passkey and by a recovery code (../README.md), on
// the proofs' shared entry (../lib.js). The passkey's page is the account
// service's own, shown in the app's window in place of the sign-in; the
// recovery code is typed on the app's own page. cyfr on Linux offers no
// passkey, so the proof sends the form the sign-in shows where the app
// uses them, and gives the passkey's page a virtual authenticator (CDP
// through its own `webContents.debugger`) in place of this computer's own,
// armed before the page loads, since the page asks for the passkey as it
// opens. A passkey a browser makes is approved here too, in the device's
// own window.

import {app, dialog, net, session} from "electron"

import {accountAndSetup, connectTo, makeAccount, passkeyAt, passkeyPage, prismAt, signInByCode, signInWays, signOut, signedIn, toDevices} from "../account.js"
import {DIRECTORY, HOME, LOOPBACK, NAME, accountShown, answerWith, appWindows, arm, atDevice, authenticator, childOfFrame, client, content,
  decisions, fault, frame, fromApp, history, inputs, js, judged, literal, load, passkeys, questions, rail, row, rows, run, section, seen,
  signedOut, submit, waitFor} from "../lib.js"

const OTHER = "desk-b"
const X_HOST = new URL(HOME).hostname
const DIR_HOST = new URL(DIRECTORY).hostname
const AGENT = "CYFR-App/1"
const UNUSED = "No passkey was used. If this computer has none saved for CYFR, sign in with your recovery code."
const NOT_OPENED = "The account service's page did not open. Check this computer's connection, then try again."

// The passkey page's store (src/policy.js ACCOUNT_STORE), which exists once
// the app is ready (armStore). Each page made in it is given a fresh virtual
// authenticator holding `arming`'s credentials, and its document is
// requested only once that is done.
let store = null
let arming = []
let armed = Promise.resolve()
async function armPage(wc, credentials) {
  const cdp = wc.debugger
  cdp.attach("1.3")
  await cdp.sendCommand("WebAuthn.enable", {enableUI: false})
  const id = (await cdp.sendCommand("WebAuthn.addVirtualAuthenticator", {options: {protocol: "ctap2", transport: "internal",
    hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true}})).authenticatorId
  for (const credential of credentials) await cdp.sendCommand("WebAuthn.addCredential", {authenticatorId: id, credential})
}
app.on("web-contents-created", (_event, wc) => {
  if (store && wc.session === store) armed = armPage(wc, arming)
})
function armStore() {
  store = session.fromPartition("cyfr-account")
  store.webRequest.onBeforeRequest((details, callback) => {
    if (details.resourceType !== "mainFrame") return callback({})
    armed.then(() => callback({}), () => callback({}))
  })
}

// The passkey picker main asks with: each question asked is noted as it is
// asked, and its answer, the proofs' (../lib.js answerWith), waits while
// the proof holds it, so a passkey's page stays while the proof reads it.
const pickerAsked = []
let held = null
const answers = dialog.showMessageBox
dialog.showMessageBox = async (...args) => {
  pickerAsked.push(args.at(-1).message)
  if (held) await held.until
  return answers(...args)
}
function hold() {
  let release
  held = {until: new Promise((resolve) => { release = resolve })}
  const mine = held
  return () => {
    if (held === mine) held = null
    release()
  }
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

// Use your passkey on the sign-in page `w`, as a computer that uses
// passkeys shows it: its form, with the proof the page holds.
const pressPasskey = (w) => js(w.webContents, `(() => {
  const f = document.createElement("form"); f.method = "post"; f.action = "/window"
  for (const [name, value] of [["proof", sessionStorage.getItem("proof") || ""], ["way", "signin"]]) {
    const i = document.createElement("input"); i.type = "hidden"; i.name = name; i.value = value; f.append(i)
  }
  document.body.append(f); f.requestSubmit(); return 1 })()`)

// The passkey's page pressed for from the sign-in, past a new passphrase,
// its authenticator holding `credentials`: answers the passphrase.
async function open(credentials) {
  arming = credentials
  const {w, passphrase} = await signInWays()
  await pressPasskey(w)
  return passphrase
}

// What the sign-in says once the passkey's page is gone and it shows in its
// place, or null.
const said = () => waitFor(async () => {
  const w = content()
  if (passkeyPage() || !w || w.webContents.isLoading() || !atDevice(w.webContents.getURL())) return null
  return js(w.webContents, `document.querySelector(".notice")?.textContent.trim() || null`)
}, "what the sign-in says", 20_000).catch(() => null)

// The passkey's page `a` sent to `url` by its own page, or loaded again where
// `url` is its own address, which a change of its address to it alone would
// not load: whether main ended the opening, closing the page, with nobody
// signed in and the sign-in, shown in its place, saying so.
async function ends(a, url) {
  await js(a.webContents, url === a.webContents.getURL() ? "location.reload(); 1" : `location.href = ${literal(url)}; 1`)
  return await said() === NOT_OPENED && await signedOut()
}

// A frame of `url` made in the passkey's page `a`: whether the engine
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

async function accountPhase() {
  armStore()
  // @desk-a made, with the CYFR set up, and @desk-b, on the second client,
  // whose passkeys the passkey's page is given as a person's own computer
  // keeps them.
  const {second, recovery} = await accountAndSetup(inputs)
  const ours = [...passkeys.values()]
  await makeAccount(second, OTHER)
  const theirs = [...passkeys.values()].filter((c) => !ours.some((o) => o.credentialId === c.credentialId))

  // unavailable: with the account service unreachable the passkey's page
  // does not open, and the sign-in says so; once it answers, the same press
  // opens it.
  arming = []
  const {w} = await signInWays()
  let told, none
  await fault(DIR_HOST, "down")
  try {
    await pressPasskey(w)
    told = await waitFor(() => js(w.webContents, `document.querySelector(".notice")?.textContent.trim() || null`), "what the sign-in says")
    none = !passkeyPage()
  } finally {
    await fault(DIR_HOST, "none")
  }
  arming = [...ours, ...theirs]
  answerWith("Cancel")
  let release = hold()
  await pressPasskey(w)
  let a = await passkeyAt(["app"])
  row("unavailable", told === `The account service could not be reached at ${DIRECTORY} from this computer. Check its connection, then try again.` && none,
    "with the account service unreachable the passkey's page does not open and the sign-in says so; once it answers, the same press opens it", {told, none})

  // in_window: the passkey's page is the account service's own, opened with
  // the app's fragment, shown in the app's window over the sign-in, which
  // stays as it stands under it, the whole window, in a view that alone names
  // the app; it asks for the passkey as it opens, nothing pressed: with two
  // accounts' passkeys the app asks which.
  const at = new URL(a.webContents.getURL())
  const bounds = a.getBounds()
  const asks = await waitFor(() => pickerAsked.includes("Sign in as") || null, "the passkey asked for", 20_000).catch(() => false)
  const children = frame().contentView.children
  const window = {view: children.includes(a.view), top: children.at(-1) === a.view,
    others: children.filter((v) => !v.webContents.getURL().startsWith(LOOPBACK + "/rail/")).length, child: childOfFrame(a),
    windows: appWindows().length}
  const agents = {page: a.webContents.getUserAgent().includes(AGENT), rail: !(await signedOut())}
  row("in_window", at.origin + at.pathname === DIRECTORY + "/account/add" && at.hash.startsWith("#app=1&attempt=") && window.view && window.top && window.others === 2 &&
    !window.child && window.windows === 0 && bounds.x === 0 && bounds.width >= 1000 && agents.page && !agents.rail && asks === true,
  "the passkey's page shows in the app's window over the sign-in, whole, names the app, and asks for the passkey as it opens",
  {at: at.origin + at.pathname, window, bounds, agents, asks})

  // choose_account: of the two accounts' passkeys the app asks which; Cancel
  // signs no one in, and the sign-in shows in the page's place, saying no
  // passkey was used.
  release()
  const cancelled = await said()
  const asked = questions.findLast((q) => q.message === "Sign in as")
  row("choose_account", asked?.buttons.slice().sort().join() === `@${NAME},@${OTHER},Cancel` && cancelled === UNUSED && await signedOut(),
    "with two accounts' passkeys the app asks which, and Cancel signs no one in: the sign-in says no passkey was used", {asked: asked?.buttons, cancelled})

  // held: the passkey's page shows this opening's page alone. A frame there
  // loads nothing and ends nothing; the CYFR's page, by a navigation or a
  // redirect, the account service's own page elsewhere, its recovery page,
  // and the same page for another attempt each end the opening, closing it.
  // Each page waits on its question meanwhile, which is answered once it is
  // gone.
  const frameURL = DIRECTORY + "/account/devices"
  const [xFrom, dirFrom] = [(await seen(X_HOST)).length, (await seen(DIR_HOST)).length]
  const both = [...ours, ...theirs]
  const shown = async () => {
    release = hold()
    await open(both)
    return passkeyAt(["app"])
  }
  a = await shown()
  const kept = {frame: await frameRefused(a, frameURL), stays: !!passkeyPage()}
  kept.home = await ends(a, HOME + "/")
  release()
  a = await shown()
  await fault(DIR_HOST, "redirect", {from: "/account/add", to: HOME + "/"})
  const id = a.webContents.id
  try {
    kept.redirect = await ends(a, DIRECTORY + "/account/add" + new URL(a.webContents.getURL()).hash) &&
      decisions.some((d) => d.window === id && d.name === "will-redirect" && d.url.split("#")[0] === HOME + "/" && d.prevented)
  } finally {
    await fault(DIR_HOST, "none")
  }
  release()
  a = await shown()
  kept.service = await ends(a, DIRECTORY + "/")
  release()
  a = await shown()
  kept.recover = await ends(a, DIRECTORY + "/account/recover" + new URL(a.webContents.getURL()).hash)
  release()
  a = await shown()
  kept.attempt = await ends(a, DIRECTORY + "/account/add" + new URL(a.webContents.getURL()).hash.replace(/attempt=[^&]+/, "attempt=" + "A".repeat(43)))
  release()
  const reached = [...(await seen(X_HOST)).slice(xFrom).filter(fromApp), ...(await seen(DIR_HOST)).slice(dirFrom).filter((r) =>
    ["/account/devices", "/", "/account/recover"].includes(r.path) && fromApp(r))].map((r) => `${r.host}${r.path}`)
  row("held", Object.values(kept).every((v) => v === true) && reached.length === 0,
    "the passkey's page loads this opening's own page and nothing else: the CYFR's page, the account service's other pages and another attempt each close it",
    {held: kept, reached})

  // back: Back on the passkey's page ends it, with no passkey used, and the
  // sign-in shows in its place.
  a = await shown()
  await js(a.webContents, `document.querySelector("#app-back").click(); 1`)
  const backSaid = await said()
  release()
  row("back", backSaid === UNUSED && !passkeyPage() && await signedOut(), "Back on the passkey's page ends it, and the sign-in shows in its place saying no passkey was used",
    {said: backSaid})

  // escape: Escape pressed on the passkey's page, which waits on its
  // question, ends it as main's own, with no passkey used, and the sign-in
  // shows in its place; its next press opens the page again.
  a = await shown()
  a.webContents.sendInputEvent({type: "keyDown", keyCode: "Escape"})
  const escapeSaid = await said()
  release()
  a = await shown()
  const pressedOn = !!a
  await js(a.webContents, `document.querySelector("#app-back").click(); 1`)
  await said()
  release()
  row("escape", escapeSaid === UNUSED && pressedOn && !passkeyPage() && await signedOut(),
    "Escape on the passkey's page ends it whatever it shows, the sign-in shows in its place saying no passkey was used, and its next press opens the page again",
    {said: escapeSaid, pressedOn})

  // no_passkey: with none on this computer the page ends with no passkey
  // used, and the sign-in shows in its place saying so; nothing is added to
  // the account.
  const keys = await addedKeys()
  const pagesFrom = history.length
  await open([])
  const noneSaid = await said()
  row("no_passkey", noneSaid === UNUSED && history.slice(pagesFrom).some((url) => url.startsWith(DIRECTORY + "/account/add#")) &&
    (await addedKeys()).length === keys.length && await signedOut(),
  "with no passkey on this computer the page ends, the sign-in says no passkey was used, and nothing is added to the account", {said: noneSaid})

  // passkey: @desk-a chosen, its passkey adds this computer's key to the
  // account and signs the app in as @desk-a, nothing pressed on the page;
  // the CYFR then opens by that key, nothing asked.
  const before = await addedKeys()
  answerWith(`@${NAME}`)
  const passphrase = await open(both)
  await signedIn()
  const after = await addedKeys()
  const from = history.length
  let prism = await connectTo()
  row("passkey", await accountShown() === `@${NAME}` && after.length === before.length + 1 && !passkeyPage() &&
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

  // rail_mode: light or dark is the person's own under Preferences, and the
  // rail beside the page shows the one the page does: the page declares the
  // ground of its mode (its theme-color), main hears it and tells the rail.
  // Left to the system again, both are as the system is.
  await judged("rail_mode", "Light or Dark chosen under Preferences shows on the rail beside the page too, and System gives both back to the system", async () => {
    await js(prism.webContents, `document.querySelector("#settings-icon-preferences").click(); 1`)
    await waitFor(() => js(prism.webContents, `!!document.querySelector("#appearance button")`), "Preferences' Appearance")
    const railIs = () => js(rail().webContents, `[document.documentElement.dataset.scheme || "", getComputedStyle(document.documentElement).colorScheme]`)
    const choose = async (choice, told) => {
      await js(prism.webContents, `document.querySelector('#appearance button[phx-value-appearance="${choice}"]').click(); 1`)
      return waitFor(async () => { const is = await railIs(); return is[0] === told ? is : null }, `the rail told ${told}`)
    }
    const light = await choose("light", "light")
    const dark = await choose("dark", "dark")
    const systems = await js(prism.webContents, `matchMedia("(prefers-color-scheme: light)").matches ? "light" : "dark"`)
    const system = await choose("system", systems)
    return [light[1] === "light" && dark[1] === "dark" && system[1] === systems, {light, dark, system, systems}]
  })

  // recovery: signed out, the recovery code typed on the app's own page
  // signs in the same account with a key made fresh under new words, the
  // page saying "Signing you in…" and its field emptied as it is sent, and no
  // page of the account service's is opened for it: none of the requests
  // that name the app, which its pages alone make. Its CYFR is listed as
  // before and opens by itself, nothing more asked.
  await signOut()
  const keysBefore = await addedKeys()
  const dirBefore = (await seen(DIR_HOST)).length
  await judged("recovery", "the recovery code typed on the app's own page signs the app in with a key made fresh, the page saying Signing you in and its field emptied as it is sent, no page of the account service's opened, and the account's CYFR is there and opens by itself with nothing more asked", async () => {
    const {sent} = await signInByCode(recovery)
    const pages = (await seen(DIR_HOST)).slice(dirBefore).filter((r) => r.agent?.includes(AGENT)).map((r) => r.path)
    const start = history.length
    prism = await prismAt()
    const kept = await rows()
    const now = await addedKeys()
    return [now.length === keysBefore.length + 1 && sent.signing && sent.emptied && pages.length === 0 && kept.length === 1 && kept[0].cyfr === HOME &&
      kept[0].open && !history.slice(start).some((url) => atDevice(url) && !url.startsWith(LOOPBACK + "/rail/")),
    {kept, sent, pages, added: now.length - keysBefore.length}]
  })

  // named_alone: in the whole launch the app's name in a user agent reached
  // the account service alone, its passkey's page and that page's own reads
  // there.
  const [atX, atDir] = [(await seen(X_HOST)).filter((r) => r.agent?.includes(AGENT)), (await seen(DIR_HOST)).filter((r) => r.agent?.includes(AGENT))]
  const places = [...new Set(atDir.map((r) => r.path.split("/")[1]))].sort()
  row("named_alone", atX.length === 0 && atDir.some((r) => r.path === "/account/add") && places.every((p) => [".well-known", "account", "directory", "v1", "favicon.ico"].includes(p)),
    "only the passkey's page names the app, and only to the account service", {atX: atX.length, places})
}

run("account", {account: accountPhase})
