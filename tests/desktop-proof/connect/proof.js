// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The six-word road against a real CYFR (../README.md), on the proofs'
// shared entry (../lib.js). The app is launched three times: `connect`,
// the road itself, then `remembered` and `changed`, which read the
// account service this computer approved.

import {app} from "electron"

import {atChooser} from "../../../apps/codex/desktop/src/states.js"
import {fromCause, processLoss} from "../bound.mjs"
import {DIRECTORY, HOME, LOOPBACK, NAME, appWindows, arm, rail, childOfFrame, atBootstrap, atDevice, atHome, bare, childOfThis, chooserWindow, content, contentAt, decided, decisions, fault, frontLength, afterLock, closedAtLock, harvest, history, historyAtLock, inputs, js, judged, literal, load, PHASE, lockDetail, lockedOut, log, machine, openCYFR, opens, pageKilled, processState, question, reachedSince, record, refused, reloaded, row, run, secondClient, section, seen, sessionCookie, shownAgain, signOutsSince, signedOutOnward, sleep, submit, submitConnect, text, throughComputerLock, toldUnanswered, unansweredLoad, undisturbed, waitFor} from "../lib.js"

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

// An account service the CYFR names once reconfigured (the front's
// directory fault); nothing answers at it.
const OTHER_DIRECTORY = "https://other.test"
// How long a session may outlive its device's channel.
const ONE_MINUTE = 60_000

// The answer refusing session cookie `value`, or null while it still opens.
async function refusalOf(value) {
  const answer = await opens(value)
  return refused(answer) ? answer : null
}

async function connectPhase() {
  const second = await secondClient()

  // account: @desk-a made at the account directory with the passkey.
  await load(second, `${DIRECTORY}/account/new#name=${NAME}`)
  await arm()
  await section(second, ["choose"])
  await js(second, `document.querySelector("#name").value = ${literal(NAME)};
    document.querySelector("#name").dispatchEvent(new Event("input", {bubbles: true}));
    const a = document.querySelector("#acceptance:not([hidden]) #accept"); if (a) a.click();
    document.querySelector("#create").click()`)
  const code = await section(second, ["show-code"])
  await js(second, `document.querySelector("#saved").click()`)
  const made = await section(second, ["done", "done-return"])
  await harvest()
  row("account", made.section?.startsWith("done") && code.section === "show-code",
    `@${NAME} made at ${DIRECTORY}'s pages with a passkey, on the second client`, made)

  // setup: x.test set up by signing in with that account through its link.
  await load(second, `${HOME}/setup#${inputs.setup_token}`)
  await waitFor(() => js(second, `!!document.querySelector('[data-test="setup-sign-in"]')`), "the setup page")
  await js(second, `document.querySelector('[data-test="setup-sign-in"]').click()`)
  await waitFor(() => new URL(second.getURL()).pathname === "/account/sign", "the sign page")
  await arm()
  await section(second, ["ask"])
  await js(second, `document.querySelector("#use-passkey").click()`)
  const landed = await waitFor(() => atHome(second.getURL()) && second.getURL(), "the second client to land at the CYFR")
  row("setup", !!landed, `${HOME} set up by @${NAME}, signed in on the second client`, {at: bare(landed)})

  // media_control: this run's camera and microphone are there to grant: a
  // browser that grants them, the second client on the CYFR's page, gets
  // both.
  const ask = (where) => `Promise.all([{audio: true}, {video: true}].map((c) => ${where}.navigator.mediaDevices.getUserMedia(c)
    .then((m) => { m.getTracks().forEach((t) => t.stop()); return "granted" }, (e) => e.name)))`
  const control = await js(second, ask("window"))
  row("media_control", control.every((m) => m === "granted"),
    "the run's camera and microphone are granted to a page by a browser that allows them", {control})

  // chooser: the app's first page, with nothing to tell and, on this
  // road, no passkey.
  let w = await contentAt(atBootstrap, "the chooser")
  const chooser = await waitFor(async () => {
    const c = await js(w.webContents, `({choose: !document.querySelector("#choose").hidden, notice: document.querySelector("#notice").textContent,
      ways: ["#passkey"].filter((id) => document.querySelector(id).getClientRects().length > 0)})`)
    return c.choose && (c.notice || stateReads.includes(200)) ? c : null
  }, "the chooser's answer")
  row("chooser", chooser.notice === "" && chooser.ways.length === 0 && stateReads[0] === 403,
    "the app opens at Connect to a CYFR, with nothing to tell, though its first request went before main heard of the page",
    {...chooser, reads: [...stateReads]})

  // custom_directory: an account service other than cyfr.run is shown
  // whole and asked about.
  const dirBefore = (await seen("dir.test")).length
  await submitConnect(w.webContents)
  const asked = await question(w.webContents)
  row("custom_directory", asked.home === HOME && asked.service === DIRECTORY,
    "a CYFR on another account service than cyfr.run shows it whole and asks about it", asked)
  await js(w.webContents, `document.querySelector("#decline").click()`)
  const declined = await waitFor(() => js(w.webContents, `document.querySelector("#notice").textContent || null`), "the decline")

  // decline: Cancel said nothing was sent, and from the first question to
  // the approval below nothing of the app reached the account service.
  const again = await (async () => { await submitConnect(w.webContents); return question(w.webContents) })()
  const reached = (await reachedSince("dir.test", dirBefore)).map((r) => `${r.method} ${r.path}`)
  row("decline", declined === "Nothing was sent to that account service." && again.service === DIRECTORY && reached.length === 0,
    "Cancel says nothing was sent; until the account service is approved nothing of the app reaches it, and the next Connect asks again",
    {declined, reached})

  // device_pages: approved, the device's pages.
  await js(w.webContents, `document.querySelector("#approve").click()`)
  w = await contentAt(atDevice, "the device's pages")
  const setupPage = await waitFor(async () => (await text(w.webContents)).includes("Set up CYFR"), "the setup page")
  row("device_pages", setupPage, "once approved, the device's pages open in the content window", {url: bare(w.webContents.getURL())})

  // enrolment_page: the passphrase drawn and given, the enrolment page
  // with the key's code beside the account service's address. That the
  // key is made under the passphrase is the holder's tests' to show.
  await submit(w.webContents, "/passphrase")
  const passphrase = await waitFor(() => js(w.webContents, `document.querySelector("p.code")?.textContent.trim() || null`), "the passphrase")
  await submit(w.webContents, "/make", {secret: passphrase, again: passphrase})
  const enroll = await waitFor(() => js(w.webContents, `(() => {
    const h = [...document.querySelectorAll("h1")].map((x) => x.textContent)
    if (!h.includes("Add this device to your account")) return null
    const b = [...document.querySelectorAll("p b")].map((x) => x.textContent)
    return {code: b[0], service: b[1], add: document.querySelector("p.code")?.textContent.trim()}
  })()`), "the enrolment page")
  row("enrolment_page", enroll.service === DIRECTORY && /^[0-9a-z]{16}$/i.test(enroll.code) && enroll.add.startsWith(DIRECTORY + "/account/add#"),
    "with a passphrase given, the enrolment page shows the key's code beside the account service's address", {...enroll, add: bare(enroll.add)})

  // admission_refused: "I approved it" before any approval is refused.
  await submit(w.webContents, "/enroll", {name: NAME})
  const refusal = await waitFor(() => js(w.webContents, `document.querySelector(".notice")?.textContent.trim() || null`), "a refusal")
  row("admission_refused", /not on @?desk-a|not .*account/i.test(refusal), "a device not yet approved is refused, and says so", {refusal})

  // approved: the second client approves the key with the account's passkey.
  await load(second, enroll.add)
  await arm()
  await section(second, ["ask"])
  const secondCode = await js(second, `document.querySelector("#device-code").textContent.trim()`)
  await js(second, `document.querySelector("#add").click()`)
  const added = await section(second, ["added"])
  row("approved", added.section === "added" && secondCode === enroll.code,
    "the second client shows the same code and adds the key with the passkey", {secondCode, added})

  // prism: the device is admitted and opens Prism in the content window.
  await submit(w.webContents, "/enroll", {name: NAME})
  await openCYFR(w, passphrase)
  w = await contentAt(atHome, "Prism")
  await waitFor(() => js(w.webContents, `!!document.querySelector(".phx-connected")`), "Prism's page connected")
  const first = await sessionCookie(w)
  row("prism", !!first, "the admitted device opens Prism in the content window, signed in", {url: bare(w.webContents.getURL())})

  // The app's focus (R6), recorded and not asserted, as the forced crash
  // below: whether the canvas frame Prism shows takes focus by script
  // after a click elsewhere, and whether its press is then forwarded.
  record.appFocus = await appFocus(w)
  log(`app focus: ${JSON.stringify(record.appFocus)}`)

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

  await js(w.webContents, `[...document.querySelectorAll("button")].find((b) => b.textContent.includes("Create Key")).click()`)
  await waitFor(() => js(w.webContents, `!!document.querySelector('#api-key-form input[name="name"]')`), "the key's form")
  await js(w.webContents, `(() => { const i = document.querySelector('#api-key-form input[name="name"]'); i.value = "desktop-proof";
    i.dispatchEvent(new Event("input", {bubbles: true})); document.querySelector('#api-key-form button[type="submit"]').click() })()`)
  await waitFor(() => js(w.webContents, `!!document.querySelector('[data-test="confirm-device"]')`), "Confirm on this device")
  await js(w.webContents, `document.querySelector('[data-test="confirm-device"]').click()`)
  const confirm = await waitFor(() => appWindows().find((x) => childOfFrame(x) && x.webContents.getURL().startsWith(LOOPBACK + "/confirm")),
    "the device's confirmation window")
  const confirmForm = () => js(confirm.webContents, `!!document.querySelector('form[action="/confirm/decide"]')`)
  await waitFor(confirmForm, "the confirmation page")
  // A wrong passphrase first: refused, the same confirmation asked again,
  // and no key shown in Prism.
  const loads = () => history.length
  const loadsBefore = loads()
  await submit(confirm.webContents, "/confirm/decide", {secret: passphrase + " wrong"}, 'button[value="confirm"]')
  const wrong = await waitFor(async () => loads() > loadsBefore && !confirm.webContents.isLoading() && await confirmForm() &&
    js(confirm.webContents, `document.querySelector(".notice")?.textContent.trim() || null`), "the wrong passphrase's refusal")
  const keyAfterWrong = (await text(w.webContents)).includes("It will not be shown again")
  await submit(confirm.webContents, "/confirm/decide", {secret: passphrase}, 'button[value="confirm"]')
  const shownKey = await waitFor(async () => (await text(w.webContents)).includes("It will not be shown again"), "the key shown")
  row("confirm", !!wrong && !keyAfterWrong && shownKey,
    "a key asked for in Prism waits on this device's own window: a wrong passphrase is refused and asked again, the right one confirms it",
    {wrong, keyAfterWrong, child: confirm.isDestroyed() ? "closed" : bare(confirm.webContents.getURL())})

  // lock: the device's Lock in Prism's top bar. cyfr's lock ends the
  // session through the device's channel; the app posts no sign-out.
  let out = await lockedOut(w, "the device's Lock", () => js(w.webContents, `document.querySelector('[data-test="device-lock"]').click(); 1`))
  row("lock", signedOutOnward(out) && out.signOuts.length === 0 && out.left === null,
    "the device's Lock closes Prism, the session that opened a page opens nothing, and the app forgot it", lockDetail(out))

  // reconnect: unlocked again with the passphrase, a new session.
  const start = await openCYFR(out.back, passphrase)
  w = await contentAt(atHome, "Prism again")
  await waitFor(() => js(w.webContents, `!!document.querySelector(".phx-connected")`), "Prism's page connected")
  const renewed = await sessionCookie(w)
  row("reconnect", start[0] === "locked" && !!renewed && renewed !== out.cookie,
    "the lock left the device locked; its passphrase opens Prism again under a new session", {start})

  // computer_lock: the computer's lock and sleep are not the app's.
  const through = await throughComputerLock(w)
  row("computer_lock", undisturbed(through),
    "the computer's lock and sleep leave Prism open under the same session", through)

  // renderer_killed: Prism's page's process ended by the kill signal: the
  // page is shown again, in its window and under its session.
  const killed = await pageKilled(w)
  row("renderer_killed", shownAgain(killed),
    "Prism's page's process killed: the page is shown again in its window, signed in as before", killed)

  // unanswered, opened_again: a page of the CYFR that did not load gives
  // way to the chooser, and its way on opens Prism with the device unlocked
  // all along.
  await judged("unanswered",
    "a page of the CYFR that did not load gives way to the chooser in the same window, naming the CYFR, the device's session as it was",
    async () => {
      const {cookie, ...detail} = await unansweredLoad(w)
      return [toldUnanswered({cookie, ...detail}, false), detail]
    })
  await judged("opened_again",
    "the chooser's way on shows the device's unlocked page, and Open CYFR there opens Prism with no passphrase asked",
    async () => {
      await js(w.webContents, `document.querySelector("#words").click(); 1`)
      const reopenedPast = await openCYFR(w, passphrase)
      const reopened = await waitFor(async () => content() === w && js(w.webContents, `!!document.querySelector(".phx-connected")`),
        "Prism opened again", 30_000)
      return [JSON.stringify(reopenedPast) === '["unlocked"]' && reopened === true, {reopenedPast, reopened}]
    })

  // offline_lock: with the CYFR's front down (its control answered so) the
  // lock still closes Prism at once and, with nothing to tell, the chooser
  // goes on to the locked device's page; the session ends with the channel.
  let unreached
  await judged("offline_lock",
    "a lock while the CYFR cannot be reached closes Prism at once and goes on to the locked device's page, and the session ends with the channel",
    async () => {
      const offline = {cookie: await sessionCookie(w), from: await frontLength(),
        lockedBefore: closedAtLock.length}
      offline.before = await opens(offline.cookie)
      let ended, lockedPage
      try {
        await fault("x.test", "down")
        ended = fromCause(() => js(w.webContents, `document.querySelector('[data-test="device-lock"]').click(); 1`),
          () => refusalOf(offline.cookie), ONE_MINUTE)
        // The lock's own load of the CYFR fails before cyfr says locked: the
        // chooser that tells of it goes with the content the lock closes.
        await waitFor(() => closedAtLock.length > offline.lockedBefore, "main's lock")
        // The failure's chooser is in history before the lock and is not the lock's.
        unreached = await afterLock(historyAtLock[offline.lockedBefore], "a lock while the CYFR is unreachable")
        lockedPage = await waitFor(() => js(unreached.back.webContents, `!!document.querySelector('form[action="/unlock"]')`),
          "the locked device's page")
      } finally {
        await fault("x.test", "none")
      }
      const atOnce = closedAtLock.slice(offline.lockedBefore)
      const offlineEnded = await ended
      return [offline.before.opens && atOnce.length > 0 && atOnce.every(Boolean) && unreached.shown &&
        unreached.told === null && lockedPage && offlineEnded.within &&
        (await signOutsSince(offline.from)).length === 0,
      {before: offline.before, ended: offlineEnded, atOnce, chooser: unreached.told}]
    })
  await openCYFR(unreached.back, passphrase)
  w = await contentAt(atHome, "Prism again")
  await waitFor(() => js(w.webContents, `!!document.querySelector(".phx-connected")`), "Prism's page connected")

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
}

// R6 of the first-run plan (docs/plans/first-run-ux/plan.md, section 4),
// the canvas proof's `self_focus_quiet` (tests/canvas-proof/proof.mjs) in
// the app: for a click on the shell page (a block the step lays over it,
// which the bridge's chrome inputs hear as a press on the bar) and for a
// click in a sibling window (a sandboxed frame the step lays beside the
// canvas, of an origin of its own, as a canvas window is), the canvas's
// frame, half a second after the click, does nothing (`none`), calls
// `window.focus()` or focuses a button of its own, and then presses
// (`cyfr.press`, a control no canvas declares). The frame records its
// activation and focus around its call; the press's answer is the
// bridge's judgement: `cancelled` with no reason when the shell held no
// activation or the frame was not its active element, `too_soon` when the
// shell's own input had just spent the activation, any other answer the
// CYFR's, the press forwarded. Every script here runs without the user
// gesture the proof's `js` gives, so only the click activates anything.
// The click is the DevTools protocol's (Input.dispatchMouseEvent), which
// the engine routes to the frame under the point as a person's click: the
// webContents' own sendInputEvent hands it to the top page's widget, so a
// click over a frame of another process reaches the shell. The shell and
// the sibling record which of them heard it. Nothing is asserted, and a
// step that cannot be read is recorded so.
const FOCUS_TIMER_MS = 6_000
const CLICK_BEFORE_MS = 500
async function appFocus(w) {
  const wc = w.webContents
  const quiet = (target, code) => target.executeJavaScript(code, false)
  const out = {versions: {electron: process.versions.electron, chrome: process.versions.chrome}}
  const cdp = wc.debugger
  const attached = !cdp.isAttached()
  try {
    if (attached) cdp.attach("1.3")
    out.engine = await quiet(wc, `({brands: navigator.userAgentData ? navigator.userAgentData.brands.map((b) => b.brand + " " + b.version) : null,
      platform: navigator.userAgentData ? navigator.userAgentData.platform : null, userAgent: navigator.userAgent})`)
    const shell = await waitFor(() => quiet(wc, `(() => {
      const el = document.querySelector('[data-canvas-shown="true"] > iframe[data-frame-kind="canvas"]')
      return el ? {id: el.dataset.frameId, state: el.dataset.frameState, inert: el.inert} : null })()`), "the canvas shown", 30_000)
      .catch((e) => ({unread: String(e.message)}))
    out.shell = shell
    if (!shell.id) return out
    const frames = wc.mainFrame.framesInSubtree.filter((f) => f.url.includes("/_c/v1/"))
    const ids = await Promise.all(frames.map((f) => quiet(f, `window.cyfr ? window.cyfr.frame : null`).catch(() => null)))
    const canvas = frames[ids.indexOf(shell.id)]
    if (!canvas) return {...out, unread: "no frame of the shown canvas's id", ids}
    // The click targets, laid over the shell page at its top left.
    const boxes = await quiet(wc, `(() => {
      const on = (el, css) => { el.style.cssText = "position:fixed;z-index:2147483647;pointer-events:auto;" + css; document.body.appendChild(el); return el }
      const block = on(document.createElement("div"), "left:8px;top:8px;width:48px;height:48px;background:#888")
      block.id = "r6-shell"
      const sibling = document.createElement("iframe")
      sibling.id = "r6-sibling"; sibling.name = "r6-sibling"; sibling.setAttribute("sandbox", "allow-scripts")
      sibling.srcdoc = "<p>a sibling window</p>"
      on(sibling, "left:64px;top:8px;width:160px;height:96px;border:0;background:#fff")
      const box = (el) => { const r = el.getBoundingClientRect(); return {x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2)} }
      window.__r6heard = []
      addEventListener("pointerdown", (e) => window.__r6heard.push(e.target.id || e.target.tagName), true)
      return {shell: box(block), sibling: box(sibling)} })()`)
    // The sibling's own count of the presses it heard, set by this step
    // (an inline script of its own would be refused by the page's policy,
    // which a srcdoc frame inherits).
    const siblingFrame = await waitFor(() => wc.mainFrame.frames.find((f) => f.name === "r6-sibling" && f.url === "about:srcdoc") ?? null, "the sibling window")
    await quiet(siblingFrame, `window.heard = 0; addEventListener("pointerdown", () => window.heard++, true); 1`)
    out.at = boxes
    // Past any activation the proof's own scripts gave the shell.
    await sleep(6_000) // sleep-ok: the shell's last scripted activation runs out
    out.rows = {}
    for (const target of ["shell", "sibling"]) {
      for (const mode of ["none", "window", "element"]) {
        const key = `${target}_${mode}`
        try {
          wc.focus()
          const before = await quiet(wc, `(() => { const el = document.getElementById(${literal(shell.id)})
            if (document.activeElement && document.activeElement !== document.body) document.activeElement.blur()
            return {has_focus: document.hasFocus(), active: navigator.userActivation.isActive, dropped: Number(el.dataset.dropped || "0")} })()`)
          const inFrame = quiet(canvas, `new Promise((done) => setTimeout(async () => {
            const active = () => navigator.userActivation ? navigator.userActivation.isActive : null
            const entry = {at: Date.now(), active_before: active(), been_active: navigator.userActivation.hasBeenActive, focus_before: document.hasFocus()}
            let button = null
            try {
              if (${literal(mode)} === "window") window.focus()
              else if (${literal(mode)} === "element") {
                button = document.createElement("button"); button.textContent = "r6"; document.body.appendChild(button); button.focus()
              }
            } catch (e) { entry.threw = String(e) }
            entry.focus_after = document.hasFocus()
            entry.element_focused = button !== null && document.activeElement === button
            entry.press = await Promise.race([Promise.resolve(window.cyfr.press("r6-probe")).catch((e) => ({threw: String(e)})),
              new Promise((r) => setTimeout(() => r({outcome: "no answer within 3 s"}), 3000))])
            if (button) button.remove()
            done(entry)
          }, ${FOCUS_TIMER_MS}))`)
          const heardBefore = await quiet(siblingFrame, `window.heard`)
          await sleep(FOCUS_TIMER_MS - CLICK_BEFORE_MS) // sleep-ok: the click comes half a second before the frame's timer
          const {x, y} = boxes[target]
          const clickedAt = Date.now()
          await cdp.sendCommand("Input.dispatchMouseEvent", {type: "mouseMoved", x, y})
          await cdp.sendCommand("Input.dispatchMouseEvent", {type: "mousePressed", x, y, button: "left", clickCount: 1})
          await cdp.sendCommand("Input.dispatchMouseEvent", {type: "mouseReleased", x, y, button: "left", clickCount: 1})
          const frameRead = await inFrame
          const after = await quiet(wc, `(() => { const el = document.getElementById(${literal(shell.id)})
            const a = document.activeElement
            const heard = window.__r6heard.splice(0)
            return {has_focus: document.hasFocus(), active: navigator.userActivation.isActive, active_element_is_frame: a === el,
              active_element: a ? (a.id || a.tagName) : null, dropped: Number(el.dataset.dropped || "0"), shell_heard: heard} })()`)
          after.sibling_heard = (await quiet(siblingFrame, `window.heard`)) - heardBefore
          out.rows[key] = {before, frame: {...frameRead, click_before_timer_ms: frameRead.at - clickedAt}, after,
            forwarded: !!frameRead.press && !frameRead.press.threw && frameRead.press.outcome !== "cancelled" && frameRead.press.outcome !== "no answer within 3 s"}
        } catch (e) {
          out.rows[key] = {unread: String(e?.message ?? e)}
        }
        // Past the lifespan of whatever this row spent.
        await sleep(2_000) // sleep-ok: the bridge's activation lifespan runs out before the next row
      }
    }
  } catch (e) {
    out.unread = String(e?.message ?? e)
  } finally {
    if (attached && cdp.isAttached()) cdp.detach()
    await quiet(wc, `["r6-shell", "r6-sibling"].forEach((id) => document.getElementById(id)?.remove()); 1`).catch(() => null)
  }
  return out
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

// What a Connect in the chooser `w` led to: the question about an
// account service, or the device's pages without one.
async function connected(w) {
  await submitConnect(w.webContents)
  return landed()
}

// Where the content went: the question about an account service, or the
// device's pages without one.
function landed() {
  return waitFor(async () => {
    const c = content()
    if (!c || c.webContents.isLoading()) return null
    if (atDevice(c.webContents.getURL())) return {next: "the device's pages"}
    if (!atBootstrap(c.webContents.getURL())) return null
    return js(c.webContents, `document.querySelector("#confirm").hidden ? null :
      ({next: "asked", home: document.querySelector("#named").textContent, service: document.querySelector("#service").textContent})`)
  }, "the device's pages or a question")
}

// remembered: launched again, the app presses the CYFR selected last by
// itself; the account service this computer approved for it is not asked
// about again, and the device's pages ask for the passphrase again: this
// road keeps no sign-in.
async function rememberedPhase() {
  await judged("remembered", "launched again, the app opens the CYFR selected last by itself, and its approved account service is not asked about again",
    async () => {
      const next = await landed()
      return [next.next === "the device's pages", next]
    })
  const locked = await js(content().webContents, `!!document.querySelector('form[action="/unlock"]')`)
  row("asks_again", locked && !(await sessionCookie(content())),
    "launched again, the six-word road keeps no session and asks for the passphrase again", {locked})
}

// changed: the CYFR now names another account service (its front
// rewrites the account directory its sign-in page names): Connect asks
// about that one though the earlier was approved, and the earlier
// approval has ended: named again, it is asked about again.
async function changedPhase() {
  // The CYFR selected last opens by itself at the launch; Connect on the
  // rail leaves it for the chooser.
  await landed()
  await js((await waitFor(() => rail(), "the rail")).webContents, `location.assign("/rail/connect"); 1`)
  const w = await chooserWindow()
  await fault("x.test", "directory", {directory: OTHER_DIRECTORY})
  const other = await connected(w)
  row("directory_changed", other.next === "asked" && other.service === OTHER_DIRECTORY,
    "a CYFR that names another account service than the one approved is asked about afresh", other)
  await js(w.webContents, `document.querySelector("#decline").click()`)
  await waitFor(() => js(w.webContents, `document.querySelector("#notice").textContent || null`), "the decline")
  await fault("x.test", "none")
  const dirBefore = (await seen("dir.test")).length
  const back = await connected(w)
  const reached = (await reachedSince("dir.test", dirBefore)).length
  row("approval_ended", back.next === "asked" && back.service === DIRECTORY && reached === 0,
    "once the CYFR named another, the earlier approval has ended: named again, it is asked about again, and nothing reached it", {...back, reached})
}

run("connect", {connect: connectPhase, remembered: rememberedPhase, changed: changedPhase})
