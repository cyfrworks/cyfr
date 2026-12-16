// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The CYFR app joining a CYFR by its link (../README.md, the link shape),
// on the six-word road, on the proofs' shared entry (../lib.js). x.test
// keeps its browser address, where the person's account sets it up and
// this computer's key is first admitted, and has its link on, through the
// relay stand-in. The app is given the link: it shows this computer's
// request and is refused until the person allows that request under
// Devices in Prism at x.test, then opens Prism at the CYFR's private
// address, every connection of its through the link.

import {net} from "electron"

import {accountAndSetup, connectOnward, enrolDevice} from "../account.js"
import {LOOPBACK, HOME, appWindows, atBootstrap, atDevice, childOfFrame, chooserWindow, content, contentAt, inputs, js, literal,
  question, rail, reachedSince, row, run, seen, submit, waitFor} from "../lib.js"

const LINK = inputs.link
const PRIVATE = inputs.private
const PORT = new URL(PRIVATE).port

// A press on the rail: its own top frame going to `path`, which main
// answers.
async function press(path) {
  const r = await waitFor(() => rail(), "the rail")
  await js(r.webContents, `location.assign(${literal(path)}); 1`)
}
const select = (home) => press("/rail/select?cyfr=" + encodeURIComponent(home))
const listed = () => js(rail().webContents, `[...document.querySelectorAll("#cyfrs a")].map((a) => a.title)`)

// Prism at `home`, its page connected, in the content.
const prismAt = (home) => waitFor(async () => {
  const w = content()
  if (!w || w.webContents.isLoading()) return null
  const url = w.webContents.getURL()
  if (!url.startsWith(home + "/") || /^\/(login|setup|auth\/)/.test(new URL(url).pathname)) return null
  return await js(w.webContents, `!!document.querySelector(".phx-connected")`) ? w : null
}, `Prism at ${home}`)

// From the device's pages at a CYFR to Prism there: the passphrase where
// the device is locked, Open CYFR where it is unlocked.
async function unlockTo(home, passphrase) {
  const acted = new Set()
  await waitFor(async () => {
    const w = content()
    if (!w || w.webContents.isLoading()) return null
    const url = w.webContents.getURL()
    if (url.startsWith(home + "/")) return true
    if (!atDevice(url)) return null
    const page = await js(w.webContents, `document.querySelector('form[action="/open"]') ? "unlocked" :
      document.querySelector('form[action="/unlock"]') ? "locked" : null`)
    if (page && !acted.has(page + url)) {
      acted.add(page + url)
      if (page === "locked") await submit(w.webContents, "/unlock", {secret: passphrase})
      else await submit(w.webContents, "/open")
    }
    return null
  }, `Prism at ${home}, from the device's pages`)
  return prismAt(home)
}

// The request the chooser shows for the link's CYFR, once shown.
const joinShown = (wc) => waitFor(() => js(wc, `document.querySelector("#join").hidden ? null : ({
  cyfr: document.querySelector("#joining").textContent, request: document.querySelector("#request").textContent,
  code: document.querySelector("#code").textContent, check: document.querySelector("#check").textContent,
  qr: !!document.querySelector("#qr svg path")?.getAttribute("d"), notice: document.querySelector("#notice").textContent})`),
"this computer's request")

// What a request of the content's session to `url` answers: its status,
// or the failure's name. The session's own network stack, its proxy
// setting included, as the CYFR's page's requests go.
async function asked(ses, url) {
  try {
    const r = await ses.fetch(url, {redirect: "manual"})
    return r.status
  } catch (e) {
    return e.name ?? "failed"
  }
}

async function linkPhase() {
  // enrolled: the account made and x.test set up with it on the second
  // client; this computer's key added to the account and admitted at
  // x.test through its browser address; Prism open there.
  const {second} = await accountAndSetup(inputs)
  let w = await connectOnward()
  const passphrase = await enrolDevice(w, second)
  await unlockTo(HOME, passphrase)
  row("enrolled", true, "this computer's key is admitted at x.test by its browser address, and Prism opens there")

  // request: given the link, the chooser shows this computer's request to
  // the CYFR's private address, its code and check and its QR code; the
  // rail lists that address.
  await press("/rail/connect")
  w = await chooserWindow()
  await js(w.webContents, `document.querySelector("#address").value = ${literal(LINK)};
    document.querySelector("#connect").requestSubmit(); 1`)
  const first = await joinShown(w.webContents)
  const rows = await waitFor(async () => (await listed()).includes(PRIVATE) && listed(), "the rail to list the private address")
  row("request", first.cyfr === PRIVATE && /^cyfr-join\/1\/[0-9a-f]{64}$/.test(first.request) &&
    /^[0-9a-f]{4}( [0-9a-f]{4}){3}$/.test(first.code) && /^[0-9a-f]{8}$/.test(first.check) && first.qr,
  "given the link, the app shows this computer's request to the CYFR's private address, with its code, check and QR code", {...first, rows})

  // refused: the link lets nothing of this computer's through while its
  // request is not allowed: asked again, twice and more, the chooser still
  // shows the same request.
  const asks = () => js(w.webContents, `performance.getEntriesByType("resource").filter((e) => e.name.endsWith("/bootstrap/connect")).length`)
  const before = await asks()
  await waitFor(async () => await asks() >= before + 2, "two more asks", 60_000)
  const still = await joinShown(w.webContents)
  row("refused", still.request === first.request && still.cyfr === PRIVATE,
    "until its request is allowed the CYFR does not let this computer in: asked again, the app shows the same request", {asks: await asks() - before})

  // approved: in Prism at x.test, Devices takes the pasted request, and
  // the allowing is confirmed on this device with its passphrase; Devices
  // then lists the installation.
  await select(HOME)
  await contentAt(atDevice, "the device's pages at x.test")
  w = await unlockTo(HOME, passphrase)
  await js(w.webContents, `document.querySelector("#open-settings").click(); 1`)
  await waitFor(() => js(w.webContents, `!!document.querySelector("#settings-icon-devices")`), "Settings' icons")
  await js(w.webContents, `document.querySelector("#settings-icon-devices").click(); 1`)
  await waitFor(() => js(w.webContents, `!!document.querySelector('[data-test="pairing-install-entry"]')`), "Devices")
  await js(w.webContents, `(() => { const i = document.querySelector('[data-test="pairing-install-entry"]'); i.value = ${literal(first.request)};
    i.dispatchEvent(new Event("input", {bubbles: true})); document.querySelector('[data-test="pairing-install"]').requestSubmit(); return 1 })()`)
  // A card's buttons take no press until a moment after it is drawn
  // (system_layer/state.js): a script's click waits until it is pressable.
  await waitFor(() => js(w.webContents, `!!document.querySelector('[data-test="confirm-device"]:not([aria-disabled="true"])')`), "Confirm on this device")
  await js(w.webContents, `document.querySelector('[data-test="confirm-device"]').click(); 1`)
  const confirm = await waitFor(() => appWindows().find((x) => childOfFrame(x) && x.webContents.getURL().startsWith(LOOPBACK + "/confirm")),
    "the device's confirmation window")
  await waitFor(() => js(confirm.webContents, `!!document.querySelector('form[action="/confirm/decide"]')`), "the confirmation page")
  await submit(confirm.webContents, "/confirm/decide", {secret: passphrase}, 'button[value="confirm"]')
  // The installation's row is named by its code, the one the chooser
  // showed in groups of four.
  const named = "CYFR app " + first.code.replaceAll(" ", "")
  const installs = await waitFor(() => js(w.webContents, `(() => { const n = [...document.querySelectorAll('[data-test="device-name"]')]
    .map((x) => x.textContent.trim()).filter((t) => t.startsWith("CYFR app")); return n.length ? n : null })()`), "the installation on Devices")
  row("approved", installs.length === 1 && installs[0] === named,
    "Devices takes the pasted request, confirmed on this device, and lists the installation by the code it showed", {installs, named})

  // prism: the private address pressed on the rail is let in through the
  // link: its account service asked about as any CYFR's, the device's
  // pages unlocked there, and Prism opened at the private address. Its
  // session sends the private address to the app's proxy and nothing else
  // of the app's reaches x.test meanwhile.
  const fromX = (await seen("x.test")).length
  await select(PRIVATE)
  w = await contentAt(atBootstrap, "the chooser connecting to the private address")
  const asked_ = await question(w.webContents)
  await js(w.webContents, `document.querySelector("#approve").click(); 1`)
  await contentAt(atDevice, "the device's pages at the private address")
  w = await unlockTo(PRIVATE, passphrase)
  const ses = w.webContents.session
  const routes = {cyfr: await ses.resolveProxy(PRIVATE + "/"), own: await ses.resolveProxy(LOOPBACK + "/")}
  const reachedX = (await reachedSince("x.test", fromX)).map((r) => `${r.method} ${r.path}`)
  row("prism", asked_.home === PRIVATE && /^SOCKS5 127\.0\.0\.1:\d+$/.test(routes.cyfr) && routes.own === "DIRECT" && reachedX.length === 0,
    "once allowed, the app opens Prism at the CYFR's private address through the link, its session's route the app's proxy",
    {asked: asked_, routes, reachedX, at: w.webContents.getURL().split(/[?#]/)[0]})

  // routed_alone: the session reaches the private address through the
  // link, and neither this host's loopback listener of the same CYFR at
  // its port, which the engine's own rule would give the private name,
  // nor any other private name; the app's own network, unrouted, reaches
  // that listener, so its refusal is the route's.
  const through = await asked(ses, PRIVATE + "/api/health")
  const loopback = await asked(ses, `http://127.0.0.1:${PORT}/api/health`)
  const other = await asked(ses, `http://h-aaaaaaaaaaaaaaaa.localhost:${PORT}/api/health`)
  const direct = await net.fetch(`http://127.0.0.1:${PORT}/api/health`).then((r) => r.status, (e) => e.name)
  row("routed_alone", through === 200 && typeof loopback !== "number" && typeof other !== "number" && direct === 200,
    "Prism's session reaches the private address through the link alone: not the CYFR's loopback listener here, nor another name",
    {through, loopback, other, direct})
}

run("link", {link: linkPhase})
