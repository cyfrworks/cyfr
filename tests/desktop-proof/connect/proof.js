// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The app's one sign-in and a CYFR in it, against a real CYFR
// (../README.md), on the proofs' shared entry (../lib.js): signed in by an
// approval on the person's other device, as Linux offers, this computer's
// key under its six words. The app is launched twice: `connect`, the road
// itself, then `remembered`, which is asked for the six words once and opens
// the CYFR by itself.

import {readFileSync, writeFileSync} from "node:fs"
import path from "node:path"

import {app, nativeImage} from "electron"

import {atChooser} from "../../../apps/codex/desktop/src/states.js"
import invitationQr from "../../fixtures/invitation_qr.json"
import vector from "../../fixtures/link_code.json"
import {connectTo, makeAccount, passkeyPage, prismAt, setUp, signInPage, signInWays, toLock, unlock} from "../account.js"
import {fromCause, processLoss} from "../bound.mjs"
import {DIRECTORY, HOME, LOOPBACK, NAME, PHASE, accountShown, appWindows, arm, rail, childOfFrame, atBootstrap, atHome, bare, childOfThis,
  chooserWindow, closedAs, closedOut, content, decided, decisions, fault, footShown, frontLength, history, inputs, js, judged, literal, load, log,
  machine, opens, pageKilled, processState, reachedSince, record, refused, reloaded, row, rows, run, secondClient, section, seen,
  sessionCookie, shot, shownAgain, signedOut, signOutsSince, sleep, submit, submitConnect, text, throughComputerLock, unansweredLoad,
  undisturbed, waitFor} from "../lib.js"

// The chooser's first request (assets/chooser.js) and main's word that the
// chooser's document committed (did-navigate) reach main on different
// pipes, in either order. In the connect phase main hears the launch's
// first commit of the chooser only once that page's first request has
// passed main's header hook (onSendHeaders follows the hook's answer), so
// that request goes without the run token, as it can on a slow machine.
// The listeners are added as a page is made, before main's (../lib.js).
// Every answer to a read of the chooser's state, its status, in order.
const stateReads = []
const firstRequests = new Map()
const watched = new WeakSet()
let holding = PHASE === "connect"
app.on("web-contents-created", (_event, wc) => {
  if (!watched.has(wc.session)) {
    watched.add(wc.session)
    wc.session.webRequest.onSendHeaders({urls: [`${LOOPBACK}/bootstrap/*`]}, (d) => {
      if (d.method === "POST") firstRequests.get(d.webContentsId)?.()
    })
    wc.session.webRequest.onCompleted({urls: [`${LOOPBACK}/bootstrap/state`]}, (d) => stateReads.push(d.statusCode))
  }
  const sent = new Promise((resolve) => firstRequests.set(wc.id, resolve))
  const on = wc.on.bind(wc)
  wc.on = (name, listener) => on(name, name !== "did-navigate" ? listener : (event, url, ...rest) => {
    if (!holding || !atChooser(url)) return listener(event, url, ...rest)
    holding = false
    log(`window ${wc.id} did-navigate held until the chooser's first request`)
    sent.then(() => listener(event, url, ...rest))
  })
})

// Where this launch's six words wait for the next: the app's own user's file
// in the proof's container, out of what the run keeps.
const WORDS = path.join(app.getPath("home"), "proof-words")
// An account service the CYFR names once reconfigured (the front's
// directory fault); nothing answers at it.
const OTHER_DIRECTORY = "https://other.test"
// How long a session may outlive its device's channel.
const ONE_MINUTE = 60_000

// A picture of `rows`, a QR code's modules (link_code.json), as a PNG
// file's bytes in base64: four pixels a module, dark on light, in a quiet
// zone of four modules.
function codePicture(rows, scale = 4) {
  const side = (rows.length + 8) * scale
  const bgra = Buffer.alloc(side * side * 4, 0xff)
  for (let y = 0; y < side; y++) {
    for (let x = 0; x < side; x++) {
      if (rows[Math.floor(y / scale) - 4]?.[Math.floor(x / scale) - 4] === "1") bgra.fill(0, (y * side + x) * 4, (y * side + x) * 4 + 3)
    }
  }
  return nativeImage.createFromBitmap(bgra, {width: side, height: side}).toPNG().toString("base64")
}

// The invitation at a CYFR's browser address that invitation_qr.json holds,
// as the CYFR's page draws its code: its link, and the code's modules as
// rows, "1" for a dark one, read off the SVG's runs.
function invitationCode() {
  const code = invitationQr.codes.find((c) => c.link.startsWith("https://"))
  const side = Number(/viewBox="0 0 (\d+) /.exec(code.svg)[1])
  const rows = Array.from({length: side}, () => Array(side).fill("0"))
  for (const [, x, y, n] of code.svg.matchAll(/M(\d+) (\d+)h(\d+)/g)) {
    for (let i = 0; i < Number(n); i++) rows[Number(y)][Number(x) + i] = "1"
  }
  return {link: code.link, rows: rows.map((r) => r.join(""))}
}

// The picture `png` (base64) dropped on the chooser as a file is dropped:
// what its reader then says, the field and how many Connects it made.
async function dropped(wc, png) {
  await js(wc, `(() => { const bytes = Uint8Array.from(atob(${literal(png)}), (c) => c.charCodeAt(0)), d = new DataTransfer()
    d.items.add(new File([bytes], "code.png", {type: "image/png"}))
    document.querySelector("#address").value = ""
    document.body.dispatchEvent(new DragEvent("drop", {dataTransfer: d, bubbles: true, cancelable: true})); return 1 })()`)
  return waitFor(() => js(wc, `(() => { const r = document.querySelector("#read")
    return /^Reading/.test(r.textContent) ? null : {said: r.textContent, bad: r.className === "bad", field: document.querySelector("#address").value,
      connects: performance.getEntriesByType("resource").filter((e) => e.name.endsWith("/bootstrap/connect")).length} })()`), "the picture read")
}

// The answer refusing session cookie `value`, or null while it still opens.
async function refusalOf(value) {
  const answer = await opens(value)
  return refused(answer) ? answer : null
}

async function connectPhase() {
  const second = await secondClient()

  // account: @desk-a made at the account directory with the passkey.
  const code = await makeAccount(second)
  row("account", /^CYFR-/.test(code), `@${NAME} made at ${DIRECTORY}'s pages with a passkey, on the second client`)

  // setup: x.test set up by signing in with that account through its link.
  await setUp(second, HOME, inputs.setup_token)
  row("setup", atHome(second.getURL()), `${HOME} set up by @${NAME}, signed in on the second client`, {at: bare(second.getURL())})

  // media_control: this run's camera and microphone are there to grant: a
  // browser that grants them, the second client on the CYFR's page, gets
  // both.
  const ask = (where) => `Promise.all([{audio: true}, {video: true}].map((c) => ${where}.navigator.mediaDevices.getUserMedia(c)
    .then((m) => { m.getTracks().forEach((t) => t.stop()); return "granted" }, (e) => e.name)))`
  const control = await js(second, ask("window"))
  row("media_control", control.every((m) => m === "granted"),
    "the run's camera and microphone are granted to a page by a browser that allows them", {control})

  // signed_out: with nobody signed in the app is its sign-in, the whole
  // width of the window, asking whether the person has an @name, over the
  // app's foot, which offers Check for updates alone.
  const first = await signInPage()
  const ways = await js(first.webContents, `[...document.querySelectorAll("main button, main a.button")].map((b) => b.textContent.trim())`)
  const bounds = first.getBounds()
  const outFoot = await footShown()
  row("signed_out", await signedOut() && ways.join() === "Yes, sign in,No, get your @name" && bounds.x === 0 && bounds.width >= 1000 &&
    outFoot.join() === "Check for updates",
  "the app opens at its sign-in, the whole width of the window, which asks whether the person has an @name, over the foot, which offers Check for updates alone",
  {ways, bounds, foot: outFoot})

  // enrolment_page: the passphrase drawn and given, the ways in, and the
  // approval's page with the key's code beside the account service's
  // address. That the key is made under the passphrase is the holder's
  // tests' to show.
  const {w: page, passphrase} = await signInWays()
  const offered = await js(page.webContents, `[...document.querySelectorAll("main button, main a.button")].filter((b) => !b.closest("template")).map((b) => b.textContent.trim())`)
  await submit(page.webContents, "/phone")
  const enroll = await waitFor(() => js(page.webContents, `(() => {
    const h = [...document.querySelectorAll("h1")].map((x) => x.textContent)
    if (!h.includes("Approve on your phone")) return null
    const b = [...document.querySelectorAll("p b")].map((x) => x.textContent)
    return {code: b[0], service: b[1], add: document.querySelector("p.code")?.textContent.trim()}
  })()`), "the enrolment page")
  row("enrolment_page", offered.join() === "Approve on your phone,Sign in with the code,Back" && enroll.service === DIRECTORY &&
    /^[0-9a-z]{16}$/i.test(enroll.code) && enroll.add.startsWith(DIRECTORY + "/account/add#"),
  "with a passphrase given, the sign-in offers an approval on a phone and the recovery code, and the approval's page shows the key's code beside the account service's address",
  {offered, ...enroll, add: bare(enroll.add)})

  // admission_refused: "I approved it" before any approval is refused.
  await submit(page.webContents, "/enroll", {name: NAME})
  const refusal = await waitFor(() => js(page.webContents, `document.querySelector(".notice")?.textContent.trim() || null`), "a refusal")
  row("admission_refused", /not on @?desk-a|not .*account/i.test(refusal) && await signedOut(), "a computer not yet approved is refused, and says so", {refusal})

  // approved: the second client approves the key with the account's passkey.
  await load(second, enroll.add)
  await arm()
  await section(second, ["ask"])
  const secondCode = await js(second, `document.querySelector("#device-code").textContent.trim()`)
  await js(second, `document.querySelector("#add").click()`)
  const added = await section(second, ["added"])
  row("approved", added.section === "added" && secondCode === enroll.code,
    "the second client shows the same code and adds the key with the passkey", {secondCode, added})

  // signed_in: approved, the app is signed in at once, its six words asked
  // no more: the rail with the account at its foot and no CYFR, beside
  // Connect, which has nothing to tell. Nothing of the app has reached the
  // CYFR.
  const fromX = (await seen(new URL(HOME).hostname)).length
  await submit(page.webContents, "/enroll", {name: NAME})
  let w = await chooserWindow()
  const chooser = await waitFor(async () => {
    const c = await js(w.webContents, `({choose: !document.querySelector("#choose").hidden, notice: document.querySelector("#notice").textContent})`)
    return c.choose && (c.notice || stateReads.includes(200)) ? c : null
  }, "the chooser's answer")
  const reachedX = (await reachedSince(new URL(HOME).hostname, fromX)).length
  row("signed_in", chooser.notice === "" && stateReads[0] === 403 && await accountShown() === `@${NAME}` && (await rows()).length === 0 && reachedX === 0 && !passkeyPage(),
    "approved, the app is signed in at once: it shows the account and no CYFR, at Connect, with nothing to tell, though the page's first request went before main heard of it, and nothing has reached the CYFR",
    {...chooser, reads: [...stateReads], account: await accountShown(), reachedX})

  // foot: with no CYFR in its list the app is Connect to CYFR Server, one
  // column, the whole width of the window, over its foot, which holds the
  // account's @name, Sign out and Check for updates: no list at its left.
  const [footAt, pageAt] = [rail().getBounds(), w.getBounds()]
  const footWords = await footShown()
  const title = await js(w.webContents, `document.querySelector("#choose h1").textContent.trim()`)
  row("foot", title === "Connect to CYFR Server" && footWords.join() === `@${NAME},Sign out,Check for updates` && pageAt.x === 0 && footAt.x === 0 &&
    footAt.width === pageAt.width && footAt.y >= pageAt.y + pageAt.height && footAt.height < 100,
  "with no CYFR the app is Connect to CYFR Server over its foot, which holds the account's @name, Sign out and Check for updates, and no list",
  {title, foot: footWords, footAt, pageAt})

  // code_reader: a picture of a CYFR's code, a setup link as long as a
  // real one, dropped on Connect puts the link in the field and connects
  // nothing, and so does one of an invitation at a CYFR's browser address,
  // as a CYFR's page draws it for a browser or a phone; one with no code is
  // refused beside the reader.
  const read = await dropped(w.webContents, codePicture(vector["codes"][0].rows))
  const invitation = invitationCode()
  const invited = await dropped(w.webContents, codePicture(invitation.rows))
  await shot("code-reader-invitation", w)
  const blank = await dropped(w.webContents, codePicture([]))
  const READ = "The link from the code is in the field above. Press Connect."
  row("code_reader", read.field === vector["link"] && read.said === READ && !read.bad && read.connects === 0 &&
    invited.field === invitation.link && invited.said === READ && !invited.bad && invited.connects === 0 &&
    blank.field === "" && blank.bad && /^No code could be read/.test(blank.said),
  "a picture of a CYFR's code, or of an invitation at its browser address, dropped on Connect puts its link in the field and connects nothing; " +
    "one with no code is refused beside the reader",
  {read: {...read, field: read.field === vector["link"] ? "the link" : read.field.length},
    invited: {...invited, field: invited.field === invitation.link ? "the invitation" : invited.field.length}, blank})

  // camera: Use the camera gets this run's camera, video alone, at
  // Connect, whose microphone is refused; the page going as the CYFR opens
  // below ends its tracks.
  await js(w.webContents, `document.querySelector("#camera").click(); 1`)
  const camera = await waitFor(() => js(w.webContents, `(() => { const v = document.querySelector("#seen")
    if (v.hidden || !v.videoWidth) return null
    window.proofTracks = v.srcObject.getTracks()
    return {kinds: proofTracks.map((t) => t.kind), button: document.querySelector("#camera").textContent, said: document.querySelector("#read").textContent} })()`),
  "the camera's picture at Connect")
  const microphone = await js(w.webContents, `navigator.mediaDevices.getUserMedia({audio: true}).then((m) => { m.getTracks().forEach((t) => t.stop()); return "granted" }, (e) => e.name)`)
  await js(w.webContents, `document.querySelector("#camera").click(); 1`)
  const ended = await waitFor(() => js(w.webContents, `(window.proofTracks.every((t) => t.readyState === "ended") &&
    document.querySelector("#seen").hidden && document.querySelector("#seen").srcObject === null) || null`), "the camera to stop")
  row("camera", camera.kinds.join() === "video" && camera.button === "Close the camera" && camera.said === "Hold the code up to the camera." &&
    microphone === "NotAllowedError" && ended === true,
  "Connect gets the camera, video alone, while the microphone is refused to it; closed there, the camera's tracks end",
  {camera, microphone})

  // other_service: a CYFR that names another account service than the one
  // the app is signed in at is refused by name, opens nothing and is not
  // listed.
  await fault("x.test", "directory", {directory: OTHER_DIRECTORY})
  await submitConnect(w.webContents)
  const other = await waitFor(async () => {
    const words = await js(w.webContents, `document.querySelector("#notice").textContent`)
    return words && !words.endsWith("\u2026") ? words : null
  }, "the refusal")
  await fault("x.test", "none")
  row("other_service", other === `This device's account is at the account service ${DIRECTORY}, not at ${OTHER_DIRECTORY}, which this CYFR uses, so nothing was sent there.` &&
    (await rows()).length === 0, "a CYFR whose people's accounts are elsewhere is refused by name, and is not listed", {other})

  // prism: Connect opens Prism, nothing asked: the key the app holds is the
  // CYFR's one answer. The rail lists it, called CYFR.
  const typedBefore = history.length
  w = await connectTo()
  const firstCookie = await sessionCookie(w)
  const listed = await rows()
  row("prism", !!firstCookie && !history.slice(typedBefore).some((u) => u.startsWith(LOOPBACK + "/") && !atBootstrap(u) && !u.startsWith(LOOPBACK + "/rail/")) &&
    listed.length === 1 && listed[0].cyfr === HOME && listed[0].name === "CYFR" && listed[0].open,
  "Connect opens Prism signed in, with no page between that asks anything, and the rail lists the CYFR",
  {url: bare(w.webContents.getURL()), listed})

  // list: the first CYFR joined, the rail is the list at the window's left,
  // the page beside it, and at its foot the person, a round icon of one
  // letter whose menu main draws.
  const listAt = await waitFor(() => { const b = rail().getBounds(); return b.width < 100 ? b : null }, "the list at the window's left")
  const beside = w.getBounds()
  const person = await js(rail().webContents, `(() => { const a = document.querySelector("#account")
    return {shown: !a.hidden, initial: a.querySelector(".initial").textContent, label: a.getAttribute("aria-label")} })()`)
  row("list", listAt.x === 0 && listAt.y === 0 && beside.x === listAt.width && person.shown && person.initial === NAME[0].toUpperCase() &&
    person.label === `@${NAME}, menu`,
  "the first CYFR joined, the rail is the list at the window's left, the page beside it, the person's round icon of one letter at its foot",
  {listAt, beside, person})

  // A frame of Prism's page, of its own origin, which the page allows the
  // camera and the microphone. Prism's own permissions policy leaves both
  // to its origin and names neither passkey call: what refuses here is the
  // app's.
  await js(w.webContents, `new Promise((done) => { const f = document.createElement("iframe"); f.id = "proof-frame"; f.name = "proof-frame";
    f.allow = "camera; microphone"; f.srcdoc = "<p>a frame</p>"; f.onload = () => done(); document.body.appendChild(f) })`)

  // passkeys: both passkey calls, made in Prism's page and in its frame,
  // are refused by the permissions policy the app gives every content
  // document, before any authenticator is asked.
  const passkey = (where) => `(async () => { const w = ${where}; const c = new Uint8Array(32)
    // Where nothing refuses the call it waits on an authenticator the
    // content window has none of: no answer within the bound is no refusal.
    const bound = new Promise((done) => setTimeout(() => done("no answer"), 10000)) // sleep-ok: a bound on a call that may never answer
    const r = (p) => Promise.race([p.then(() => "allowed", (e) => e.name + ": " + e.message), bound])
    return [await r(w.navigator.credentials.get({publicKey: {challenge: c, rpId: location.hostname, timeout: 3000, userVerification: "discouraged"}})),
      await r(w.navigator.credentials.create({publicKey: {challenge: c, rp: {name: "proof", id: location.hostname},
        user: {id: c.slice(0, 16), name: "proof", displayName: "proof"}, pubKeyCredParams: [{type: "public-key", alg: -7}], timeout: 3000}}))] })()`
  const calls = {page: await js(w.webContents, passkey("window")), frame: await js(w.webContents, passkey(`document.querySelector("#proof-frame").contentWindow`))}
  const policy = await js(w.webContents, `(() => { const p = (d) => ["publickey-credentials-get", "publickey-credentials-create"]
    .map((f) => d.featurePolicy.allowsFeature(f)); return {page: p(document), frame: p(document.querySelector("#proof-frame").contentDocument)} })()`)
  const byPolicy = (answers) => /^NotAllowedError: .*'publickey-credentials-get' feature is not enabled/.test(answers[0]) &&
    /^NotAllowedError: .*'publickey-credentials-create' feature is not enabled/.test(answers[1])
  row("passkeys", byPolicy(calls.page) && byPolicy(calls.frame) && [...policy.page, ...policy.frame].every((a) => a === false),
    "both passkey calls, in Prism's page and in its frame, are refused by the app's permissions policy", {calls, policy})

  // media: the camera and the microphone, there to grant (media_control),
  // are refused to Prism's page and to its frame.
  const media = {page: await js(w.webContents, ask("window")),
    frame: await js(w.webContents, ask(`document.querySelector("#proof-frame").contentWindow`))}
  row("media", [...media.page, ...media.frame].every((m) => m === "NotAllowedError"),
    "the camera and the microphone are refused to Prism's page and to its frame", media)

  // navigation: each request below is one Prism's page and the frame's
  // own rules let through, so main's decision, read on its event, is what
  // refuses it: the top frame sent elsewhere, a window opened elsewhere,
  // and the frame sending the top frame on, asked from inside the frame
  // (the engine's initiator is the frame).
  const opened = await js(w.webContents, `window.open(${literal(DIRECTORY + "/")}) === null`)
  const windowAnswer = (await waitFor(() => decisions.find((d) => d.window === w.webContents.id && d.name === "window-open" &&
    d.url === DIRECTORY + "/"), "main's decision on the window asked for elsewhere")).action
  const away = DIRECTORY + "/account/devices"
  await js(w.webContents, `location.href = ${literal(away)}; "asked"`)
  const awayPrevented = await decided(w.webContents, away, false, "main's decision on the top frame sent elsewhere")
  const frame = (name) => w.webContents.mainFrame.frames.find((f) => f.name === name)
  const fromFrame = HOME + "/?from=frame"
  const topAsked = await frame("proof-frame").executeJavaScript(`top.location.href = ${literal(fromFrame)}; "asked"`, true)
  const topPrevented = await decided(w.webContents, fromFrame, false, "main's decision on the frame sending the top frame on")
  const nav = {opened, windowAnswer, awayPrevented, topAsked, topPrevented, showing: bare(w.webContents.getURL())}
  row("navigation", opened && windowAnswer === "deny" && awayPrevented && topAsked === "asked" && topPrevented && atHome(w.webContents.getURL()),
    "main refuses the top frame elsewhere, a window elsewhere and a frame moving the top frame", nav)

  // chooser_refused: what the chooser says on main's behalf is main's alone
  // to decide. Prism's page cannot send the window to the chooser with a
  // notice, by a navigation or by a redirect of a load of the CYFR's (the
  // engine's answer in the CYFR's place, by the session's request hook,
  // which the app does not use: the front sends a load to https alone); and
  // its history holds no entry of the chooser's to go back to.
  await judged("chooser_refused",
    "Prism's page cannot send the window to the chooser, by a navigation or a redirect, and its history holds no chooser to go back to: main refuses each and the page stays",
    async () => {
      const to = `${LOOPBACK}/bootstrap/#on=app&notice=unleft`, hop = "/proof-chooser"
      const wc = w.webContents
      await js(wc, "window.proofStays = true; 1")
      const at = decisions.length
      await js(wc, `location.assign(${literal(to)}); 1`)
      const navigated = await decided(wc, to, false, "main's decision on the page's load of the chooser")
      let redirected
      wc.session.webRequest.onBeforeRequest({urls: [HOME + hop]}, (_details, callback) => callback({redirectURL: to}))
      try {
        await js(wc, `location.assign(${literal(hop)}); 1`)
        redirected = await waitFor(() => decisions.slice(at).find((d) => d.window === wc.id && d.name === "will-redirect" && d.main &&
          atBootstrap(d.url)), "main's decision on the redirect to the chooser", 30_000)
      } finally {
        wc.session.webRequest.onBeforeRequest(null)
      }
      await waitFor(() => !wc.isLoading(), "the window at rest")
      const stayed = await js(wc, "window.proofStays === true")
      const entries = wc.navigationHistory.getAllEntries().map((e) => e.url)
      return [navigated === true && redirected.prevented === true && stayed === true && entries.length > 0 && entries.every((url) => url.startsWith(HOME + "/")),
        {navigated, redirected: redirected.prevented, stayed, entries: entries.map(bare)}]
    })

  // confirm: an API key asked for in Prism waits on a confirmation on this
  // device, in a window of the device's own, with the passphrase again.
  const segment = await js(w.webContents, `(() => { const a = [...document.querySelectorAll("a[href^='/a/']")][0];
    return a ? a.getAttribute("href").split("/")[2] : null })()`)
  await js(w.webContents, `location.assign(${literal(`/a/${segment}/api-keys`)})`)
  await waitFor(() => w.webContents.getURL().includes("/api-keys") && js(w.webContents, `!!document.querySelector(".phx-connected")`),
    "the API keys page")
  // prism_frame_rules: a frame Prism serves (a canvas, /_c/v1/) asking for
  // a window or for the top frame gets neither. Prism's own sandbox on
  // that frame refuses both, as the engine answers the frame at once; this
  // row shows the app keeps Prism's refusal, not a refusal of its own.
  const canvas = await waitFor(() => w.webContents.mainFrame.framesInSubtree.find((f) => f.url.includes("/_c/v1/")), "a frame Prism serves")
  const childrenBefore = appWindows().length
  const canvasAsked = await canvas.executeJavaScript(`(() => { let w; try { w = window.open(${literal(LOOPBACK + "/confirm?ref=cnr_proof")}) }
    catch (e) { return "threw " + e.name } return w === null ? "null" : "a window" })()`, true)
  const canvasTop = await canvas.executeJavaScript(`(() => { try { top.location.href = ${literal(HOME + "/?from=canvas")} }
    catch (e) { return "threw " + e.name } return "asked" })()`, true)
  const prismFrame = {asked: canvasAsked, top: canvasTop, windows: appWindows().length - childrenBefore,
    reached: decisions.some((d) => d.url === HOME + "/?from=canvas")}
  row("prism_frame_rules", canvasAsked === "null" && canvasTop.startsWith("threw") && prismFrame.windows === 0 && !prismFrame.reached,
    "Prism's own frame rules hold in the app: its canvas frame is given no window and cannot move the top frame", prismFrame)

  await js(w.webContents, `document.querySelector('[data-test="api-key-new"]').click()`)
  await waitFor(() => js(w.webContents, `!!document.querySelector('#api-key-form input[name="name"]')`), "the key's form")
  await js(w.webContents, `(() => { const i = document.querySelector('#api-key-form input[name="name"]'); i.value = "desktop-proof";
    i.dispatchEvent(new Event("input", {bubbles: true})); document.querySelector('#api-key-form button[type="submit"]').click() })()`)
  // The device confirms itself: the asking page draws no card, and the
  // device's own window opens with the change as CYFR stored it.
  const confirm = await waitFor(() => appWindows().find((x) => childOfFrame(x) && x.webContents.getURL().startsWith(LOOPBACK + "/confirm")),
    "the device's confirmation window")
  const confirmForm = () => js(confirm.webContents, `!!document.querySelector('form[action="/confirm/decide"]')`)
  await waitFor(confirmForm, "the confirmation page")
  const card = await js(w.webContents, `!!document.querySelector('#system-layer [data-test="confirmation"]')`)
  const asked = await js(confirm.webContents, `document.querySelector("h1")?.textContent.trim() || null`)
  // A wrong passphrase first: refused, the same confirmation asked again,
  // and no key shown in Prism.
  const loads = () => history.length
  const loadsBefore = loads()
  await submit(confirm.webContents, "/confirm/decide", {secret: passphrase + " wrong"}, 'button[value="confirm"]')
  const wrong = await waitFor(async () => loads() > loadsBefore && !confirm.webContents.isLoading() && await confirmForm() &&
    js(confirm.webContents, `document.querySelector(".notice")?.textContent.trim() || null`), "the wrong passphrase's refusal")
  // The key just made stands in its own part, found by its id.
  const keyShown = () => js(w.webContents, `!!document.querySelector('#api-key-made [data-test="shown-secret"]')`)
  const keyAfterWrong = await keyShown()
  await submit(confirm.webContents, "/confirm/decide", {secret: passphrase}, 'button[value="confirm"]')
  const shownKey = await waitFor(keyShown, "the key shown")
  row("confirm", !card && asked === "Make the API key desktop-proof?" && !!wrong && !keyAfterWrong && shownKey,
    "a key asked for in Prism opens this device's own window at once, no card drawn: a wrong passphrase is refused and asked again, the right one confirms it",
    {card, asked, wrong, keyAfterWrong, child: confirm.isDestroyed() ? "closed" : bare(confirm.webContents.getURL())})

  // lock: the device's Lock, on Settings' first screen, locks the app: its
  // session ends through the device's channel, with no sign-out of the app's,
  // and the app shows its locked page alone.
  const locks = async () => {
    await toLock(w)
    return closedOut(w, "the device's Lock", () => js(w.webContents, `document.querySelector('[data-test="device-lock"]').click(); 1`))
  }
  let out = await locks()
  row("lock", closedAs(out, `Unlock CYFR as @${NAME}`),
    "the device's Lock closes Prism, the session that opened a page opens nothing, and the app asks for its six words", out)

  // reconnect: the six words open the app, which opens the CYFR by itself
  // under a new session.
  await unlock(passphrase)
  w = await prismAt()
  const renewed = await sessionCookie(w)
  row("reconnect", !!renewed && renewed !== out.cookie,
    "the six words open the app, and it opens the CYFR again by itself under a new session")

  writeFileSync(WORDS, passphrase, {mode: 0o600})

  // computer_lock: the computer's lock and sleep are not the app's.
  const through = await throughComputerLock(w)
  row("computer_lock", undisturbed(through),
    "the computer's lock and sleep leave Prism open under the same session", through)

  // renderer_killed: Prism's page's process ended by the kill signal: the
  // page is shown again, in its window and under its session.
  const killed = await pageKilled(w)
  row("renderer_killed", shownAgain(killed),
    "Prism's page's process killed: the page is shown again in its window, signed in as before", killed)

  // unanswered: a page of the CYFR that did not load gives way to the
  // chooser, which says so and opens the CYFR again once it answers.
  await judged("unanswered",
    "a page of the CYFR that did not load gives way to the chooser, which says the CYFR did not answer and opens it again by itself once it does, with nothing asked",
    async () => {
      const {back, ...detail} = await unansweredLoad(w)
      w = back
      return [detail.failed && /did not answer|could not be reached|Nothing answers/.test(detail.words) && !!await sessionCookie(w), detail]
    })

  // offline_lock: with the CYFR's front down (its control answered so) the
  // lock still closes Prism at once, and the session ends with the channel.
  await judged("offline_lock",
    "a lock while the CYFR cannot be reached closes Prism at once and shows the locked app, and the session ends with the channel",
    async () => {
      // Settings is opened while the CYFR answers: its Lock is the shell's own
      // address, which needs nothing of the CYFR.
      await toLock(w)
      const cookie = await sessionCookie(w)
      const before = await opens(cookie)
      const from = await frontLength()
      let gone, heading
      try {
        await fault("x.test", "down")
        gone = fromCause(() => js(w.webContents, `document.querySelector('[data-test="device-lock"]').click(); 1`),
          () => refusalOf(cookie), ONE_MINUTE)
        heading = await waitFor(async () => {
          const c = content()
          return c && c !== w && !c.webContents.isLoading() && await signedOut() && js(c.webContents, `document.querySelector("h1").textContent.trim()`)
        }, "the locked app's page")
      } finally {
        await fault("x.test", "none")
      }
      const sessionGone = await gone
      return [before.opens && heading === `Unlock CYFR as @${NAME}` && sessionGone.within && (await signOutsSince(from)).length === 0,
        {before, heading, ended: sessionGone}]
    })
  await unlock(passphrase)
  w = await prismAt()

  // The forced crash, recorded and not asserted (../README.md): the
  // engine's own crash of Prism's page, which on some machines begins and
  // does not finish, so that the engine reports nothing. The record keeps
  // whether and when the engine reported the page gone; when it did not
  // within 15 s, the process's state and this machine's core pattern, and
  // then the proof ends that process itself and goes on.
  record.forcedCrash = await forcedCrash(w)
  log(`forced crash: ${JSON.stringify(record.forcedCrash)}`)

  // process_loss: cyfr killed while Prism holds a session: the app closes
  // its content for good and says why, posting no sign-out; the session
  // rested on cyfr's channel and ends with it, within one minute of the
  // kill: the refusal is looked for from the kill on, whenever the message
  // shows.
  const cookie = await sessionCookie(w)
  const before = await opens(cookie)
  const from = await frontLength()
  const child = childOfThis("desktop-serve")
  const {message, ended: sessionLost} = await processLoss({kill: () => process.kill(child, "SIGKILL"),
    message: () => waitFor(() => appWindows().find((x) => x.webContents.getURL().startsWith("data:")), "the app's message"),
    refusal: () => refusalOf(cookie)}, ONE_MINUTE)
  const told = decodeURIComponent(message.webContents.getURL())
  const signOuts = await signOutsSince(from)
  row("process_loss", before.opens && told.includes("CYFR stopped") && !/sign/.test(told.replace(/^.*<p>/, "")) && !content() &&
    signOuts.length === 0 && sessionLost.within,
  "cyfr's loss closes the content and tells the person; the device's session ends with its channel, with no sign-out of the app's",
  {told: told.replace(/^.*<p>/, "").replace(/<\/p>$/, ""), before, ended: sessionLost, signOuts})
  return {system: ["system_quit_lost",
    "ended by the system after cyfr's loss, the app quits, and never from inside the engine's before-quit"]}
}

// The engine's forced crash of window `w`'s page, and what followed.
async function forcedCrash(w) {
  const wc = w.webContents
  const pid = wc.getOSProcessId()
  const start = Date.now()
  const again = reloaded(w)
  const gone = new Promise((resolve) => wc.once("render-process-gone", (_e, details) =>
    resolve({reason: details.reason, afterMs: Date.now() - start})))
  const within = (ms) => Promise.race([gone, sleep(ms).then(() => null)]) // sleep-ok: how long the record waits on the engine's report
  wc.forcefullyCrashRenderer()
  const reported = await within(15_000)
  if (reported) {
    await again
    return {pid, reported}
  }
  const state = processState(pid)
  try {
    process.kill(pid, "SIGKILL")
  } catch (e) {
    await again
    return {pid, reported: null, state, machine: machine(), killed: e.code}
  }
  const afterKill = await within(15_000)
  await again
  return {pid, reported: null, state, machine: machine(), afterKill}
}

// remembered: launched again, the app asks for its six words once, and then
// opens the CYFR selected last by itself.
async function rememberedPhase() {
  const w = await waitFor(async () => {
    const c = content()
    return c && !c.webContents.isLoading() && js(c.webContents, `!!document.querySelector('form[action="/unlock"]')`).then((yes) => yes ? c : null)
  }, "the locked app's page")
  const heading = await js(w.webContents, `document.querySelector("h1").textContent.trim()`)
  row("asks_again", heading === `Unlock CYFR as @${NAME}` && await signedOut() && !(await sessionCookie(w)),
    "launched again, the app keeps no session, shows no CYFR and asks for its six words", {heading})
  // name_whole: the @name, hyphen and all, is kept on one line.
  const handle = await js(w.webContents, `(() => { const h = document.querySelector("h1 .handle")
    return h && {text: h.textContent, wraps: getComputedStyle(h).whiteSpace} })()`)
  await shot("unlock", w)
  row("name_whole", handle?.text === `@${NAME}` && NAME.includes("-") && handle.wraps === "nowrap",
    "the unlock page keeps the @name, hyphen and all, on one line", {handle})
  const passphrase = readFileSync(WORDS, "utf8")
  await judged("remembered", "its six words given, the app opens the CYFR selected last by itself, with nothing more asked", async () => {
    await unlock(passphrase)
    const prism = await prismAt()
    return [!!await sessionCookie(prism), {at: bare(prism.webContents.getURL())}]
  })
}

run("connect", {connect: connectPhase, remembered: rememberedPhase})
