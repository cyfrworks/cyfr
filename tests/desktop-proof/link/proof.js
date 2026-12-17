// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The CYFR app joining a CYFR by its link (../README.md, the link shape),
// on the proofs' shared entry (../lib.js): the app signed in once by an
// approval on the person's other device, and x.test, which nobody set up,
// joined by its setup link over the relay stand-in. Then, forgotten here and
// given the link that only reaches it, the app is an installation that CYFR
// does not know: it shows this computer's request and is refused until the
// person allows that request under Devices in Prism, opened at x.test's
// browser address, and then opens Prism at the private address, every
// connection of its through the link. Last, People there makes an
// invitation, shown as this CYFR's link with its QR code, and the app,
// forgotten here again and given that link, joins with a key the CYFR never
// saw: Prism opens, nothing asked.

import {net} from "electron"

import {connectTo, makeAccount, prismAt, signInByPhone, toDevices} from "../account.js"
import {LOOPBACK, NAME, answerWith, appWindows, atBootstrap, atDevice, childOfFrame, chooserWindow, history, inputs, js, literal, load, pickFromMenus, press,
  questions, reachedSince, row, rows, run, secondClient, seen, select, submit, waitFor} from "../lib.js"

const LINK = inputs.link
const SETUP_LINK = `${LINK}/setup#${inputs.setup_token}`
const PRIVATE = inputs.private
const PORT = new URL(PRIVATE).port
// The device's pages the app went to since `from`: the ones that ask for
// something. A CYFR opened by the app's key shows none.
const askedSince = (from) => history.slice(from).filter((url) => atDevice(url) && !/^\/(rail|update)\//.test(new URL(url).pathname))

// A link given on Connect, and the question it is answered with.
async function given(link) {
  const w = await chooserWindow()
  await js(w.webContents, `document.querySelector("#address").value = ${literal(link)}; document.querySelector("#connect").requestSubmit(); 1`)
  const asked = await waitFor(() => js(w.webContents, `document.querySelector("#ask").hidden ? null : ({
    words: document.querySelector("#ask h1").textContent, buttons: [...document.querySelectorAll("#ask button")].map((b) => b.textContent),
    notice: document.querySelector("#notice").textContent,
    others: [...document.querySelectorAll("section")].filter((s) => !s.hidden && s.id !== "ask").map((s) => s.id)})`), "Join this CYFR")
  return {w, asked}
}
const answered = (w, id) => js(w.webContents, `document.querySelector("#${id}").click(); 1`)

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
  const second = await secondClient()
  await makeAccount(second)
  const passphrase = await signInByPhone(second)

  // asked: a link asks one thing, whether to join its CYFR as the account
  // signed in; Not now lists nothing.
  let {w, asked: question} = await given(SETUP_LINK)
  await answered(w, "no")
  const declined = await waitFor(() => js(w.webContents, `document.querySelector("#choose").hidden ? null : {said: document.querySelector("#notice").textContent}`), "Connect again")
  const none = await rows()
  row("asked", question.words === `Join this CYFR as @${NAME}?` && question.buttons.join() === "Join,Not now" && question.notice === "" && question.others.length === 0 &&
    declined.said === "" && none.length === 0,
  "a link asks one thing, whether to join its CYFR as the account signed in, and Not now joins and lists nothing", {question, declined, none})

  // setup_link: Join, and Prism opens at that CYFR's private address, set
  // up by the person whose app brought its setup token, nothing else asked.
  ;({w} = await given(SETUP_LINK))
  let from = history.length
  await answered(w, "yes")
  w = await prismAt(PRIVATE)
  let listed = await rows()
  row("setup_link", askedSince(from).length === 0 && listed.length === 1 && listed[0].cyfr === PRIVATE && listed[0].name === "CYFR" && listed[0].open,
    "Join at a setup link opens Prism at a CYFR nobody had set up, with nothing more asked, and the rail lists it", {asked: askedSince(from), listed})

  // forgotten: Forget, confirmed for the name its row shows and its address,
  // takes it off the rail, with this computer's installation key there.
  pickFromMenus("Forget this CYFR on this computer")
  answerWith("Forget")
  await press("/rail/menu?cyfr=" + encodeURIComponent(PRIVATE) + "&name=CYFR")
  await chooserWindow()
  const left = await waitFor(async () => (await rows()).length === 0, "the rail without it").catch(() => false)
  row("forgotten", left === true && questions.at(-1).message === "Forget CYFR on this computer?" &&
    questions.at(-1).detail.startsWith(`The CYFR at ${PRIVATE} leaves`),
    "Forget names the CYFR, leaves it and takes it off the rail", {question: questions.at(-1)})

  // request: given the link that only reaches it, Join shows this
  // computer's request to the CYFR's private address, its code and check
  // and its QR code; the rail lists that address.
  ;({w} = await given(LINK))
  await answered(w, "yes")
  const first = await joinShown(w.webContents)
  listed = await waitFor(async () => (await rows()).some((r) => r.cyfr === PRIVATE) && rows(), "the rail to list the private address")
  row("request", first.cyfr === PRIVATE && /^cyfr-join\/1\/[0-9a-f]{64}$/.test(first.request) &&
    /^[0-9a-f]{4}( [0-9a-f]{4}){3}$/.test(first.code) && /^[0-9a-f]{8}$/.test(first.check) && first.qr,
  "given a link that only reaches, the app shows this computer's request to the CYFR's private address, with its code, check and QR code", {...first, listed})

  // refused: the link lets nothing of this computer's through while its
  // request is not allowed: asked again, twice and more, the chooser still
  // shows the same request.
  const asks = () => js(w.webContents, `performance.getEntriesByType("resource").filter((e) => e.name.endsWith("/bootstrap/connect")).length`)
  const before = await asks()
  await waitFor(async () => await asks() >= before + 2, "two more asks", 60_000)
  const still = await joinShown(w.webContents)
  row("refused", still.request === first.request && still.cyfr === PRIVATE,
    "until its request is allowed the CYFR does not let this computer in: asked again, the app shows the same request", {asks: await asks() - before})

  // approved: in Prism at x.test's browser address, which the app's key
  // opens too, Devices takes the pasted request, and the allowing is
  // confirmed on this device with its passphrase; Devices then lists the
  // installation.
  await press("/rail/connect")
  w = await connectTo()
  await toDevices(w)
  await waitFor(() => js(w.webContents, `!!document.querySelector('[data-test="pairing-install-entry"]')`), "Devices")
  // The installation's row is named by its code, the one the chooser
  // showed in groups of four.
  const named = "CYFR app " + first.code.replaceAll(" ", "")
  const installs = () => js(w.webContents, `[...document.querySelectorAll('[data-test="device-name"]')].map((x) => x.textContent.trim()).filter((t) => t.startsWith("CYFR app"))`)
  const unlisted = await installs()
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
  const allowed = await waitFor(async () => (await installs()).includes(named) && installs(), "the installation on Devices")
  row("approved", !unlisted.includes(named) && allowed.filter((n) => n === named).length === 1,
    "Devices takes the pasted request, confirmed on this device, and lists the installation by the code it showed", {unlisted, allowed, named})

  // prism: the private address pressed on the rail is let in through the
  // link and Prism opens there, nothing asked. Its session sends the
  // private address to the app's proxy and nothing else of the app's
  // reaches x.test meanwhile.
  const fromX = (await seen("x.test")).length
  from = history.length
  await select(PRIVATE)
  w = await prismAt(PRIVATE)
  const ses = w.webContents.session
  const routes = {cyfr: await ses.resolveProxy(PRIVATE + "/"), own: await ses.resolveProxy(LOOPBACK + "/")}
  const reachedX = (await reachedSince("x.test", fromX)).map((r) => `${r.method} ${r.path}`)
  row("prism", askedSince(from).length === 0 && history.slice(from).some(atBootstrap) && /^SOCKS5 127\.0\.0\.1:\d+$/.test(routes.cyfr) && routes.own === "DIRECT" && reachedX.length === 0,
    "once allowed, the app opens Prism at the CYFR's private address through the link with nothing asked, its session's route the app's proxy",
    {asked: askedSince(from), routes, reachedX, at: w.webContents.getURL().split(/[?#]/)[0]})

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

  // invitation: People, at the private address, makes an invitation for
  // anyone, shown once as this CYFR's link with /invite#<code>, with its QR
  // code, and Copy QR code where the engine can copy a picture.
  await load(w.webContents, PRIVATE + "/settings/people")
  await waitFor(() => js(w.webContents, `!!document.querySelector("#invitation-form") && !!document.querySelector(".phx-connected")`), "the invitation form")
  await js(w.webContents, `document.querySelector("#invitation-form").requestSubmit(); 1`)
  const made = await waitFor(() => js(w.webContents, `(() => {
    const link = document.querySelector('[data-test="invitation-link"]')
    return link && {link: link.textContent.trim(), qr: !!document.querySelector('[data-test="invitation-qr"] svg path'),
      copyQr: !document.querySelector('[data-test="invitation-copy-qr"]').classList.contains("hidden")}
  })()`), "the invitation's link")
  row("invitation", made.link.startsWith(LINK + "/invite#") && made.qr && made.copyQr,
    "People makes an invitation shown as this CYFR's link with its QR code, and Copy QR code shows", made)

  // invited: forgotten here, with its installation key, and given that
  // link, the app joins with a key the CYFR never saw and opens Prism at
  // the private address, nothing asked and no request shown.
  pickFromMenus("Forget this CYFR on this computer")
  answerWith("Forget")
  await press("/rail/menu?cyfr=" + encodeURIComponent(PRIVATE) + "&name=CYFR")
  await chooserWindow()
  await waitFor(async () => (await rows()).length === 0, "the rail without it")
  ;({w} = await given(made.link))
  from = history.length
  await answered(w, "yes")
  // Without the invitation the key is refused until its request is
  // allowed (refused, above): Prism opening is the invitation's doing.
  w = await prismAt(PRIVATE)
  row("invited", askedSince(from).length === 0,
    "an invitation's link opens Prism at the CYFR's private address in an app whose key it never saw, nothing asked",
    {asked: askedSince(from), at: w.webContents.getURL().split(/[?#]/)[0]})
}

run("link", {link: linkPhase})
