// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The steps every proof shares of signing the app in (README.md): the
// person's account and their CYFR, made on the second client; and the app's
// one sign-in on Linux, past the new passphrase it asks first, by an
// approval on the second client, as on a phone, by a recovery code typed on
// the app's own page, or by the name and the passphrase of an account this
// computer keeps. Each ends with the app signed in: its rail, and its
// chooser.

import {session} from "electron"

import {DIRECTORY, HOME, NAME, arm, atBootstrap, atDevice, atHome, content, contentAt, harvest, js, literal,
  load, rail, section, secondClient, submit, views, waitFor} from "./lib.js"

// The passkey page's store (src/policy.js ACCOUNT_STORE).
const ACCOUNT_STORE = "cyfr-account"

/** The passkey's page, a view of the app's window in the content's place, or undefined. */
export const passkeyPage = () => views().find((w) => w.webContents.session === session.fromPartition(ACCOUNT_STORE))

/** The passkey's page once it shows the account page's section `ids`. */
export async function passkeyAt(ids) {
  const w = await waitFor(() => passkeyPage(), "the passkey's page in the app's window")
  await section(w.webContents, ids)
  return w
}

// ---- the person's account and CYFR, on the second client ----

/**
 * The account @`name` made at the directory on the second client `second`:
 * answers its recovery code.
 */
export async function makeAccount(second, name = NAME) {
  await load(second, `${DIRECTORY}/account/new#name=${name}`)
  await arm()
  await section(second, ["choose"])
  await js(second, `document.querySelector("#name").value = ${literal(name)};
    document.querySelector("#name").dispatchEvent(new Event("input", {bubbles: true}));
    const a = document.querySelector("#acceptance:not([hidden]) #accept"); if (a) a.click();
    document.querySelector("#create").click(); 1`)
  await section(second, ["show-code"])
  const recovery = await js(second, `document.querySelector("#show-code:not([hidden]) #code").textContent.trim()`)
  await js(second, `document.querySelector("#saved").click(); 1`)
  await section(second, ["done", "done-return"])
  await harvest()
  return recovery
}

/** The CYFR at `home` set up by the second client's account, through its setup link. */
export async function setUp(second, home, token) {
  await load(second, `${home}/setup#${token}`)
  await waitFor(() => js(second, `!!document.querySelector('[data-test="setup-sign-in"]')`), `the setup page at ${home}`)
  await js(second, `document.querySelector('[data-test="setup-sign-in"]').click(); 1`)
  await waitFor(() => new URL(second.getURL()).pathname === "/account/sign", `the sign page for ${home}`)
  await arm()
  await section(second, ["ask"])
  await js(second, `document.querySelector("#use-passkey").click(); 1`)
  await waitFor(() => second.getURL().startsWith(home + "/") && !second.getURL().startsWith(home + "/login"),
    `the second client at ${home}`)
}

/**
 * The account @NAME made and the CYFR set up with it, on the second client:
 * answers the second client and the account's recovery code.
 */
export async function accountAndSetup(inputs) {
  const second = await secondClient()
  const recovery = await makeAccount(second)
  await setUp(second, HOME, inputs.setup_token)
  return {second, recovery}
}

// ---- the app's one sign-in ----

const heading = (w, words) => js(w.webContents, `[...document.querySelectorAll("h1")].some((h) => h.textContent.trim() === ${literal(words)})`)

/** The sign-in's first page, which fills the window: no rail beside it. */
export function signInPage() {
  return waitFor(async () => {
    const w = content()
    return w && !w.webContents.isLoading() && atDevice(w.webContents.getURL()) && await heading(w, "Welcome to CYFR") ? w : null
  }, "the app's sign-in")
}

/**
 * The sign-in's ways in, past the new passphrase it asks first on Linux,
 * from its first page (Yes, sign in) or from the page that asks it, where a
 * passkey's page that came to nothing left the app: answers the page and
 * the passphrase this computer's key is made under.
 */
export async function signInWays() {
  const w = await waitFor(async () => {
    const c = content()
    return c && !c.webContents.isLoading() && atDevice(c.webContents.getURL()) &&
      await js(c.webContents, `!!document.querySelector('form[action="/ways"], form[action="/passphrase"]')`) ? c : null
  }, "the sign-in")
  await js(w.webContents, `document.querySelector('form[action="/ways"]')?.requestSubmit(); 1`)
  await waitFor(() => js(w.webContents, `!!document.querySelector('form[action="/passphrase"]')`), "the sign-in's new passphrase")
  await submit(w.webContents, "/passphrase")
  const passphrase = await waitFor(() => js(w.webContents, `document.querySelector("p.code")?.textContent.trim() || null`), "the passphrase")
  await submit(w.webContents, "/make", {secret: passphrase, again: passphrase})
  await waitFor(() => js(w.webContents, `!!document.querySelector('form[action="/code"]')`), "the ways in")
  return {w, passphrase}
}

/** The app signed in: its rail, with the account at its foot, and the chooser. Answers the chooser's content. */
export async function signedIn() {
  await waitFor(async () => rail() && js(rail().webContents, `!document.querySelector("#signout").hidden`), "the rail, signed in")
  return contentAt((u) => atBootstrap(u) || atHome(u), "the app signed in")
}

/**
 * The app signed in by an approval on the second client, which shows the
 * same code: answers the passphrase this computer's key is under.
 */
export async function signInByPhone(second, name = NAME) {
  const {w, passphrase} = await signInWays()
  await submit(w.webContents, "/phone")
  const add = await waitFor(() => js(w.webContents, `[...document.querySelectorAll("h1")].some((h) => h.textContent === "Approve on your phone") &&
    document.querySelector("p.code")?.textContent.trim()`), "the code to approve")
  await load(second, add)
  await arm()
  await section(second, ["ask"])
  await js(second, `document.querySelector("#add").click(); 1`)
  await section(second, ["added"])
  await submit(w.webContents, "/enroll", {name})
  await signedIn()
  return passphrase
}

/**
 * The app signed in with the recovery code `recovery`, typed in its own
 * sign-in page's field and sent by that page's own button: answers the
 * passphrase this computer's key is under, and what the page showed in the
 * turn it sent the code: "Signing you in…" in its place, and the field
 * emptied.
 */
export async function signInByCode(recovery) {
  const {w, passphrase} = await signInWays()
  const sent = await js(w.webContents, `(() => {
    const f = document.querySelector('form[action="/code"]'), field = f.querySelector('[name="code"]')
    field.value = ${literal(recovery)}
    f.requestSubmit(f.querySelector("button"))
    return {emptied: field.value === "", signing: [...document.querySelectorAll("main h1")].some((h) => !h.closest("[hidden]") &&
      h.textContent.trim() === "Signing you in\u2026")}
  })()`)
  await signedIn()
  return {passphrase, sent}
}

/** The locked app opened with its passphrase. */
export async function unlock(passphrase) {
  const w = await waitFor(async () => {
    const c = content()
    return c && !c.webContents.isLoading() && atDevice(c.webContents.getURL()) &&
      await js(c.webContents, `!!document.querySelector('form[action="/unlock"]')`) ? c : null
  }, "the locked app's page")
  await submit(w.webContents, "/unlock", {secret: passphrase})
  return signedIn()
}

/** An account this computer keeps signed in again by its name, then its passphrase. */
export async function returnAs(name, passphrase) {
  const w = await signInPage()
  await submit(w.webContents, "/return", {name})
  await waitFor(() => js(w.webContents, `!!document.querySelector('form[action="/return"] input[name="secret"]')`), `the page that asks @${name}'s passphrase`)
  await submit(w.webContents, "/return", {secret: passphrase})
  return signedIn()
}

/** Sign out, on the rail's foot, the list's or the page's. */
export async function signOut() {
  await js(rail().webContents, `document.querySelector("#signout").click(); 1`)
  return signInPage()
}

/** Connect to the CYFR at `home`, which opens with nothing asked: answers Prism there. */
export async function connectTo(home = HOME) {
  const w = await contentAt(atBootstrap, "the chooser")
  await waitFor(() => js(w.webContents, `!document.querySelector("#choose").hidden && !document.querySelector("#connecting").disabled`), "the chooser's form")
  await js(w.webContents, `document.querySelector("#address").value = ${literal(home)}; document.querySelector("#connect").requestSubmit(); 1`)
  return prismAt(home)
}

/** Prism at `home`, its page connected, in the content. */
export async function prismAt(home = HOME) {
  return waitFor(async () => {
    const w = content()
    if (!w || w.webContents.isLoading()) return null
    const url = w.webContents.getURL()
    if (!url.startsWith(home + "/") || /^\/(login|setup|auth\/)/.test(new URL(url).pathname)) return null
    return await js(w.webContents, `!!document.querySelector(".phx-connected")`) ? w : null
  }, `Prism at ${home}`)
}

/** Settings, Devices, in Prism shown in `w`. */
export async function toDevices(w) {
  await js(w.webContents, `document.querySelector("#open-settings").click(); 1`)
  await waitFor(() => js(w.webContents, `!!document.querySelector("#settings-icon-devices")`), "Settings' icons")
  await js(w.webContents, `document.querySelector("#settings-icon-devices").click(); 1`)
}

/** Settings in Prism shown in `w`, where the device's Lock stands beside the search. */
export async function toLock(w) {
  await js(w.webContents, `document.querySelector("#open-settings").click(); 1`)
  await waitFor(() => js(w.webContents, `!!document.querySelector('[data-test="device-lock"]')`), "Settings' Lock")
}

/**
 * The account and the CYFR set up on the second client, the app signed in by
 * its approval and Prism opened: answers the second client, the passphrase
 * and the recovery code.
 */
export async function accountAndPrism(inputs) {
  const {second, recovery} = await accountAndSetup(inputs)
  const passphrase = await signInByPhone(second)
  await connectTo()
  return {second, passphrase, recovery}
}
