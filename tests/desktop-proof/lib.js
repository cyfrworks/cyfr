// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What every proof against a real CYFR shares (README.md): a disposable
// entry, bundled from a script's proof.js, that runs the production app,
// startApp of apps/codex/desktop/src/app.js with the installed cyfr, and
// drives it from inside its own main process through each window's
// webContents. No port opens. Beside the app, one window of the proof's
// own is the person's second client: another browser with the account's
// passkey on Chromium's virtual authenticator, attached in process
// through its webContents.debugger.
//
// Each row is a claim about the running app, and fails when the behaviour
// it names is broken; the proof stops at the first row that fails. A
// script's run.sh starts the app once for each of its phases through
// launch.sh (CYFR_DESKTOP_PROOF_PHASE); each launch appends its rows to
// FIXTURE/out/NAME.txt (a PASS or FAIL line a row, then RESULT PHASE
// passed or failed) and writes NAME-PHASE.json. Nothing it records holds
// a credential: no page text, only addresses, headings and notices, and
// everything it writes is scrubbed first (write, scrub.mjs). A phase may
// end as the person ends the app, by quitting, as a kill ends it
// (finish), its record written first, or as the system ends it
// (systemEnds), judged as the engine goes.

import {spawn} from "node:child_process"
import {createHash} from "node:crypto"
import {appendFileSync, chmodSync, mkdirSync, readFileSync, readdirSync, writeFileSync} from "node:fs"
import path from "node:path"

import {BaseWindow, BrowserWindow, Menu, app, dialog, net, powerMonitor, session} from "electron"

import {startApp} from "../../apps/codex/desktop/src/app.js"
import {js} from "./act.mjs"
import {MARKER, scrub, scrubbed} from "./scrub.mjs"

export const FIXTURE = process.env.CYFR_DESKTOP_PROOF_FIXTURE
export const PHASE = process.env.CYFR_DESKTOP_PROOF_PHASE
export const OUT = path.join(FIXTURE, "out")
export const inputs = JSON.parse(readFileSync(path.join(FIXTURE, "inputs.json"), "utf8"))
export const HOME = inputs.home
export const DIRECTORY = inputs.directory
export const LOOPBACK = "http://127.0.0.1:7340"
export const NAME = "desk-a"
export const STEP_MS = 60_000
export const SECOND_CLIENT = "CYFR desktop proof second client"
export const PROBE = "CYFR desktop proof probe"

// Camera and microphone that a page granted them would get: the media rows
// show the app's refusal, not a missing device (the second client's media
// row is the control), and the connect proof's camera row the one grant.
app.commandLine.appendSwitch("use-fake-device-for-media-stream")

export const said = []
// For each time main said the app's account closed or a session ended,
// whether it had closed every window of the content's before it awaited
// anything.
export const closedAtLock = []
export const record = {rows: [], stopped: null}
// Every line the proof writes goes through here, and its record through
// scrubbed (finish), so that a credential is gone before a byte is written.
const write = (file, line) => appendFileSync(path.join(OUT, file), `${scrub(line)}\n`)
export const log = (line) => write(`${proof}.log`, `${new Date().toISOString()} ${line}`)

export function row(name, ok, what, detail = {}) {
  record.rows.push({name, ok: !!ok, what, detail})
  write(`${proof}.txt`, `${ok ? "PASS" : "FAIL"} ${name}: ${what}${ok ? "" : ` ${scrubbed(detail)}`}`)
  log(`${ok ? "PASS" : "FAIL"} ${name} ${scrubbed(detail)}`)
  if (!ok) throw new Stop(name)
}

export class Stop extends Error {}

// The row `name` as `look` judges it, answering [ok, detail]. A look that
// cannot be had (a control refused, a wait that ran out) fails that row,
// where it would otherwise stop the proof with no row named.
export async function judged(name, what, look) {
  const [ok, detail] = await look().catch((e) => [false, {threw: String(e?.message ?? e)}])
  row(name, ok, what, detail)
}

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms)) // sleep-ok: the proof's polling interval

export async function waitFor(check, what, ms = STEP_MS) {
  const until = Date.now() + ms
  let last
  while (Date.now() < until) {
    try {
      last = await check()
      if (last) return last
    } catch (e) {
      last = e.message
    }
    await sleep(200)
  }
  throw new Error(`timed out waiting for ${what} (${JSON.stringify(last)})`)
}

// A value written into a script the proof runs in a page: JSON, with the
// characters that could end a script or a line in it escaped.
export const literal = (value) => JSON.stringify(value).replace(/[<>\/\u2028\u2029]/g,
  (c) => `\\u${c.charCodeAt(0).toString(16).padStart(4, "0")}`)

export {js}
export const text = (wc) => js(wc, "document.body ? document.body.innerText : ''")

// ---- the app's windows, as the person sees them ----

export let client = null // the person's second client, the proof's own window

// A menu of the rail's, which main draws with Electron's own: the
// person's pick is stood in for here, the item `pick` names or its first,
// with what it offered recorded.
export const menus = []
let picked = ""
/** The next menus' item by its label, or with none their first. */
export function pickFromMenus(label = "") {
  picked = label
}
Menu.buildFromTemplate = (template) => ({closePopup() {}, popup() {
  menus.push(template.map((item) => item.label))
  const item = template.find((i) => i.label === picked) ?? template[0]
  log(`menu: offered ${JSON.stringify(menus.at(-1))}, picked ${item?.label}`)
  setImmediate(() => item?.click?.())
}})


// The app's own questions, which main asks with Electron's dialog: the
// person's answer is stood in for here, the button `answerWith` names or
// each one's first, with what was asked recorded.
export const questions = []
let answering = ""
/** The next questions' answer, by its button, or with none their first. */
export function answerWith(button = "") {
  answering = button
}
dialog.showMessageBox = async (...args) => {
  const {message, detail, buttons} = args.at(-1)
  questions.push({message, detail, buttons})
  const response = Math.max(0, buttons.indexOf(answering))
  log(`asked: ${message} ${JSON.stringify(buttons)}, answered ${buttons[response]}`)
  return {response, checkboxChecked: false}
}

/**
 * Whether window `w` is a child of the app's window. The engine answers a
 * child's parent with an object of its own, never the frame itself, so
 * the two are told by id.
 */
export const childOfFrame = (w) => !!frame() && w.getParentWindow()?.id === frame().id

export function appWindows() {
  return BrowserWindow.getAllWindows().filter((w) => !w.isDestroyed() && w !== client)
}

/** The app's one window, which holds the rail and the content as views. */
export function frame() {
  return BaseWindow.getAllWindows().find((w) => !w.isDestroyed() && !(w instanceof BrowserWindow)) ?? null
}

// Each view of the app's window as the proofs read a window: one object
// for each view, so two reads of the same view are the same. Its page is
// the one it had when first read: a closed view answers none.
const asWindows = new WeakMap()
function asWindow(view) {
  if (!asWindows.has(view)) {
    const wc = view.webContents
    asWindows.set(view, {view, webContents: wc, getParentWindow: () => null, getBounds: () => view.getBounds(),
      isDestroyed: () => wc.isDestroyed(),
      isVisible: () => !wc.isDestroyed() && !!frame()?.isVisible() && frame().contentView.children.includes(view)})
  }
  return asWindows.get(view)
}

/** The views of the app's window, the rail's and the content's. */
export function views() {
  const f = frame()
  return f ? f.contentView.children.filter((v) => v.webContents && !v.webContents.isDestroyed()).map(asWindow) : []
}

/** The rail's view: the list of CYFRs beside the content, or the foot under it. */
export function rail() {
  return views().find((w) => w.webContents.getURL().startsWith(LOOPBACK + "/rail/"))
}

/** What the app's foot holds, each shown part's words, in order. */
export const footShown = () => js(rail().webContents, `[...document.querySelectorAll("#foot > :not([hidden])")].map((e) => e.textContent.trim())`)

/** Whether nobody is signed in: the rail, where it shows, offers no Sign out. */
export const signedOut = async () => !rail() || await js(rail().webContents, `document.querySelector("#signout").hidden`)

// The content: the view of the app's window showing a page of the device
// or the CYFR.
export function content() {
  return views().find((w) => /^https?:/.test(w.webContents.getURL()) &&
    !["/rail/", "/update/"].some((own) => w.webContents.getURL().startsWith(LOOPBACK + own)))
}

export async function contentAt(test, what) {
  return waitFor(() => {
    const w = content()
    return w && !w.webContents.isLoading() && test(w.webContents.getURL()) ? w : null
  }, what)
}

export const atBootstrap = (url) => url.startsWith(LOOPBACK + "/bootstrap/")
export const atDevice = (url) => url.startsWith(LOOPBACK + "/") && !atBootstrap(url)
export const atHome = (url) => url.startsWith(HOME + "/") && !/^\/(login|setup|auth\/)/.test(new URL(url).pathname)

// A form of the device's pages, by its action, its fields set (a checkbox
// ticked when its value is the one given), submitted.
export async function submit(wc, action, fields = {}, button = null) {
  await js(wc, `(() => {
    const f = document.querySelector('form[action="${action}"]')
    if (!f) throw new Error("no form ${action} on " + location.origin + location.pathname)
    for (const [k, v] of Object.entries(${literal(fields)})) {
      const inputs = f.querySelectorAll('[name="' + k + '"]')
      if (!inputs.length) throw new Error("no field " + k)
      for (const i of inputs) if (i.type === "checkbox") i.checked = i.value === v; else i.value = v
    }
    const b = ${button ? `f.querySelector(${literal(button)})` : "null"}
    f.requestSubmit(b || undefined)
  })()`)
}

// ---- the fronts and the CYFR, from outside the app ----

export async function seen(host) {
  const r = await fetch(`${inputs.fronts[host]}/seen`)
  return (await r.json()).seen
}

// Whether a request the front recorded came from the app: anything but
// the second client, the proof's probe and the CYFR's own server, which
// reads its accounts there as CYFR/<version>.
export const fromApp = (r) => r.agent !== SECOND_CLIENT && r.agent !== PROBE && !/^CYFR\/\d/.test(r.agent ?? "")

// What of the app reached `host` since `from` requests had.
export async function reachedSince(host, from) {
  return (await seen(host)).slice(from).filter(fromApp)
}

// The front of `host` set to `mode` (front.mjs): it must answer that it took it.
export async function fault(host, mode, fields = {}) {
  const r = await fetch(`${inputs.fronts[host]}/fault`, {method: "POST", headers: {"content-type": "application/json"},
    body: JSON.stringify({mode, ...fields})})
  const answer = await r.json()
  if (r.status !== 200 || answer.mode !== mode) throw new Error(`the front of ${host} did not take ${mode}: ${r.status} ${JSON.stringify(answer)}`)
  return answer
}

export let probes = 0

// Whether the session cookie `value` still opens a page of the CYFR at
// `at`, asked from a session of the proof's own holding that cookie alone.
export async function opens(value, at = HOME) {
  const probe = session.fromPartition(`proof-probe-${++probes}`)
  probe.setUserAgent(PROBE)
  await probe.cookies.set({url: at, name: "_cyfr_key", value, secure: true})
  return new Promise((resolve, reject) => {
    const r = net.request({url: at + "/", session: probe, useSessionCookies: true, redirect: "manual"})
    r.on("redirect", (status, _method, location) => {
      resolve({status, location, opens: false})
      r.abort()
    })
    r.on("response", (answer) => {
      resolve({status: answer.statusCode, location: null, opens: answer.statusCode === 200})
      answer.resume()
    })
    r.on("error", reject)
    r.end()
  })
}

// A probe's answer is a refusal when the CYFR sends it to its sign-in.
export const refused = (answer, at = HOME) => !answer.opens && [302, 303].includes(answer.status) && new URL(answer.location, at).pathname === "/login"

export async function sessionCookie(w, at = HOME) {
  const cookies = await w.webContents.session.cookies.get({url: at, name: "_cyfr_key"})
  return cookies[0]?.value ?? null
}

// ---- the second client ----

export async function secondClient() {
  client = new BrowserWindow({show: true, width: 1000, height: 800, webPreferences: {partition: "persist:proof-second-client"}})
  // Its own user agent, so the fronts tell its requests from the app's.
  client.webContents.session.setUserAgent(SECOND_CLIENT)
  client.webContents.setUserAgent(SECOND_CLIENT)
  // The control for the media rows: this browser grants a page the camera
  // and the microphone.
  client.webContents.session.setPermissionRequestHandler((_wc, permission, callback) => callback(permission === "media"))
  client.webContents.session.setPermissionCheckHandler((_wc, permission) => permission === "media")
  client.webContents.debugger.attach("1.3")
  client.webContents.on("console-message", (event) => log(`second client console: ${event.message}`))
  // Electron answers a discoverable sign-in only through this event: the
  // person's one account is the one they pick.
  client.webContents.session.on("select-webauthn-account", (event, details, callback) => {
    event.preventDefault()
    callback(details.accounts[0]?.credentialId ?? null)
  })
  return client.webContents
}

// The person's passkeys, as their platform keeps them: the credentials
// each authenticator made, read back after each ceremony and given to the
// fresh authenticator armed before the next (an authenticator lives in
// the page it was added to).
export const passkeys = new Map()
export let authenticator = null

// A ceremony runs in the focused document alone: the second client is
// brought to the front, as the person brings the browser they sign in
// with, and given a fresh authenticator holding the passkeys.
export async function arm() {
  client.show()
  client.focus()
  client.webContents.focus()
  const cdp = client.webContents.debugger
  await harvest()
  if (authenticator) await cdp.sendCommand("WebAuthn.removeVirtualAuthenticator", {authenticatorId: authenticator}).catch(() => {})
  await cdp.sendCommand("WebAuthn.enable", {enableUI: false})
  authenticator = (await cdp.sendCommand("WebAuthn.addVirtualAuthenticator", {options: {protocol: "ctap2",
    transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true,
    automaticPresenceSimulation: true}})).authenticatorId
  for (const credential of passkeys.values()) {
    await cdp.sendCommand("WebAuthn.addCredential", {authenticatorId: authenticator, credential})
  }
  log(`armed with ${passkeys.size} passkey(s): ${[...passkeys.values()].map((c) => `${c.rpId} resident=${c.isResidentCredential}`).join(", ")}`)
}

export async function harvest() {
  if (!authenticator) return
  const got = await client.webContents.debugger.sendCommand("WebAuthn.getCredentials", {authenticatorId: authenticator})
    .catch(() => ({credentials: []}))
  for (const c of got.credentials) {
    const known = passkeys.get(c.credentialId)
    if (!known || c.signCount >= known.signCount) passkeys.set(c.credentialId, c)
  }
}

// The account pages' shown section and the error it says.
export const shown = (wc) => js(wc, `(() => {
  const s = [...document.querySelectorAll("main > section")].find((x) => !x.hidden)
  const e = s && [...s.querySelectorAll(".error, #refused-text")].map((x) => x.hidden ? "" : x.textContent.trim()).find(Boolean)
  return {section: s ? s.id : null, error: e || null}
})()`)

export async function section(wc, ids) {
  return waitFor(async () => {
    const s = await shown(wc)
    return ids.includes(s.section) || s.error ? s : null
  }, `the account page to show ${ids.join(" or ")}`)
}

export async function load(wc, url) {
  if (wc.getURL().split("#")[0] === url.split("#")[0]) await wc.loadURL("about:blank")
  await wc.loadURL(url).catch(() => {})
}

// ---- steps the proofs share ----

// A press on the rail: its own top frame going to `path`, which main
// answers.
export async function press(path) {
  const r = await waitFor(() => rail(), "the rail")
  await js(r.webContents, `location.assign(${literal(path)}); 1`)
}
export const select = (home) => press("/rail/select?cyfr=" + encodeURIComponent(home))

// The rail's rows, as it shows them, and the account at its foot.
export const rows = () => js(rail().webContents, `[...document.querySelectorAll("#cyfrs a")].map((a) => ({cyfr: a.title,
  name: a.querySelector(".name").textContent.replace(/\u200b/g, ""), open: a.getAttribute("aria-current") === "page"}))`)
export const accountShown = () => js(rail().webContents, `document.querySelector("#who").textContent`)

// The chooser's Connect for the CYFR, submitted.
export async function submitConnect(wc) {
  await js(wc, `document.querySelector("#address").value = ${literal(HOME)};
    document.querySelector("#connect").requestSubmit()`)
}

// Pictures of what a person sees, for a run on one's own machine alone
// (home.sh's PROOF_SHOTS): the page in the content view at a desk's width
// and at a phone's, written to OUT/shots as NAME-desk.png and
// NAME-phone.png, the app's window put back as it was. Unset, nothing.
export async function shot(name, w) {
  if (!process.env.PROOF_SHOTS) return
  const f = frame()
  const was = f.getContentSize()
  // The folder is the client user's, in OUT, which the host removes as
  // the run ends (home.sh): open to all, as OUT is, so that it can.
  const shots = path.join(OUT, "shots")
  mkdirSync(shots, {recursive: true})
  chmodSync(shots, 0o777)
  for (const [size, [width, height]] of [["desk", [1280, 800]], ["phone", [420, 860]]]) {
    f.setContentSize(width, height)
    await sleep(600) // sleep-ok: the page is laid out again at its new size before its picture
    const image = await w.webContents.capturePage()
    writeFileSync(path.join(shots, `${name}-${size}.png`), image.toPNG())
  }
  f.setContentSize(...was)
  await sleep(300) // sleep-ok: the page is laid out again at its own size before the proof goes on
}

export async function chooserWindow() {
  const w = await contentAt(atBootstrap, "the chooser")
  await waitFor(() => js(w.webContents, `!document.querySelector("#choose").hidden`), "the chooser's form")
  return w
}

// The decision main took on a navigation to `url` in window `wc` (its
// event, as the proof's listener reads it after main's): whether main
// prevented it.
export async function decided(wc, url, frame, what) {
  const d = await waitFor(() => decisions.find((x) => x.window === wc.id && x.url === url &&
    x.name === (frame ? "will-frame-navigate" : "will-navigate") && x.main === !frame), what)
  return d.prevented
}

// Each sign-out the app's windows posted to the CYFR since `from`.
export const signOutsSince = async (from) => (await reachedSince(new URL(HOME).hostname, from))
  .filter((r) => r.method === "POST" && r.path === "/auth/logout").map((r) => ({status: r.status, fault: r.fault}))
export const frontLength = async () => (await seen(new URL(HOME).hostname)).length

// The app's account closed by `act`, seen whole: the session's cookie opening
// a page of the CYFR before it; whether main closed the content at once; what
// the app then shows, its page's heading with nobody on the rail; every sign-out posted
// from the app's windows, as the CYFR's front saw it answered; and the cookie
// after.
export async function closedOut(w, why, act) {
  const cookie = await sessionCookie(w)
  const before = await opens(cookie)
  const from = await frontLength()
  const closedBefore = closedAtLock.length
  await act()
  const shows = await waitFor(async () => {
    const c = content()
    if (!c || c === w || c.webContents.isLoading() || !atDevice(c.webContents.getURL())) return null
    return {heading: await js(c.webContents, `document.querySelector("h1").textContent.trim()`), rail: !(await signedOut())}
  }, `the app's sign-in after ${why}`)
  const atOnce = closedAtLock.slice(closedBefore)
  const after = await waitFor(async () => {
    const answer = await opens(cookie)
    return refused(answer) ? answer : null
  }, `the session's end after ${why}`)
  return {before, after, closedAtOnce: atOnce.length > 0 && atOnce.every(Boolean), shows, signOuts: await signOutsSince(from), cookie}
}
// The session that opened a page opens nothing now, the content closed at
// once, the app posted no sign-out, and it shows `heading` with nobody on the rail.
export const closedAs = (out, heading) => out.before.opens && refused(out.after) && out.closedAtOnce && out.signOuts.length === 0 &&
  out.shows.heading === heading && !out.shows.rail

// A page of the CYFR asked for in `w` while its front takes nothing: main
// said it, the chooser says the CYFR did not answer and that the app keeps
// trying, and once the front takes requests again Prism is back, with
// nothing pressed or typed.
export async function unansweredLoad(w) {
  const host = new URL(HOME).hostname
  const from = await frontLength()
  const saidBefore = said.length
  const page = "/threads"
  let words
  await fault(host, "down")
  try {
    await js(w.webContents, `location.assign(${literal(`${page}?q=${MARKER}#${MARKER}`)}); 1`)
    words = await waitFor(async () => {
      const c = content()
      if (!c || !atBootstrap(c.webContents.getURL()) || c.webContents.isLoading()) return null
      const notice = await js(c.webContents, `document.querySelector("#notice").textContent`)
      return notice.endsWith("The app keeps trying.") ? notice : null
    }, "the chooser after a load that failed", 30_000)
  } finally {
    await fault(host, "none")
  }
  const back = await waitFor(async () => {
    const c = content()
    return c && !c.webContents.isLoading() && atHome(c.webContents.getURL()) && await js(c.webContents, `!!document.querySelector(".phx-connected")`) ? c : null
  }, "Prism, once its CYFR answers again")
  return {back, words, said: said.slice(saidBefore).filter((l) => /did not load|left: /.test(l)),
    failed: (await reachedSince(host, from)).some((r) => r.path === page && r.fault === "down")}
}

// The computer locked and asleep, as the system tells every program, while
// Prism shows in `w`: what of the session it changed.
export async function throughComputerLock(w) {
  const cookie = await sessionCookie(w)
  const from = await frontLength()
  const shownBefore = history.length
  for (const signal of ["lock-screen", "suspend"]) powerMonitor.emit(signal)
  await sleep(2000) // sleep-ok: how long the proof watches for what must not happen
  const stands = !w.isDestroyed() && content() === w && atHome(w.webContents.getURL())
  return {stands, chooser: history.slice(shownBefore).some(atBootstrap), same: stands && (await sessionCookie(w)) === cookie,
    after: await opens(cookie), signOuts: await signOutsSince(from)}
}
export const undisturbed = (out) => out.stands && !out.chooser && out.same && out.after.opens && out.signOuts.length === 0

// Prism's page's process ended by the kill signal, as the kernel ends one
// when memory runs out: what the engine reported, and the page shown again.
export async function pageKilled(w) {
  const cookie = await sessionCookie(w)
  const from = await frontLength()
  const wc = w.webContents
  const killed = {pid: wc.getOSProcessId()}
  const saidBefore = said.length
  wc.once("render-process-gone", (_e, details) => { killed.reason = details.reason })
  const again = reloaded(w)
  log(`killing the renderer of window ${wc.id}, pid ${killed.pid}`)
  process.kill(killed.pid, "SIGKILL")
  await again
  return {...killed, locks: said.slice(saidBefore).filter((l) => l.startsWith("locked:")), window: content() === w, shows: atHome(wc.getURL()), same: (await sessionCookie(w)) === cookie,
    after: await opens(cookie), signOuts: await signOutsSince(from)}
}
export const shownAgain = (out) => out.reason === "killed" && out.locks.length === 0 && out.window && out.shows && out.same && out.after.opens &&
  out.signOuts.length === 0

// Prism's page loaded again in `w` and connected, once it next finishes a load.
export function reloaded(w) {
  let loaded = false
  w.webContents.once("did-finish-load", () => { loaded = true })
  return waitFor(async () => loaded && !w.webContents.isLoading() && js(w.webContents, `!!document.querySelector(".phx-connected")`),
    "Prism's page shown again")
}

// What tells one session cookie from another, and when it ends, with
// nothing of the cookie itself.
export async function sessionMark(w, at = HOME) {
  const [cookie] = await w.webContents.session.cookies.get({url: at, name: "_cyfr_key"})
  return cookie ? {digest: createHash("sha256").update(cookie.value).digest("hex").slice(0, 16), expires: cookie.expirationDate ?? null} : null
}

// A process's state as /proc shows it: its state line, what it waits in,
// and its core size limit; or why it could not be read.
export function processState(pid) {
  const read = (file) => {
    try {
      return readFileSync(`/proc/${pid}/${file}`, "utf8")
    } catch (e) {
      return `unreadable: ${e.code}`
    }
  }
  return {state: /^State:\s*(.*)$/m.exec(read("status"))?.[1] ?? read("status"), waits: read("wchan").trim(),
    coreLimit: /^Max core file size.*$/m.exec(read("limits"))?.[0]?.replace(/\s+/g, " ") ?? read("limits")}
}

// What this machine does with a crashing process: its core pattern and
// this process's core size limit.
export function machine() {
  let corePattern
  try {
    corePattern = readFileSync("/proc/sys/kernel/core_pattern", "utf8").trim()
  } catch (e) {
    corePattern = `unreadable: ${e.code}`
  }
  return {corePattern, coreLimit: processState(process.pid).coreLimit}
}

// Every address a window of the app was sent to, in order.
export const history = []
// Main's decision on each navigation: the proof's listeners are added as
// a window is made, before main's, and read the event a tick later.
export const decisions = []
// An address as a row's detail keeps it, scrubbed before it is cut short.
export const bare = (url) => scrub(url).split("#")[0].slice(0, 120)
// Every page's, a window's or a view's of the app's one window: the rail
// and the content are views, which no browser-window-created announces.
app.on("web-contents-created", (_event, wc) => {
  const id = wc.id
  log(`page ${id} created (${wc.getType()})`)
  wc.on("did-start-navigation", (details) => {
    if (details.isMainFrame) history.push(details.url)
    if (details.isMainFrame) log(`window ${id} starts ${bare(details.url)}`)
  })
  // Main's window handler, set after this, answers through this wrapper,
  // which records each answer as main's decision on that request.
  const setHandler = wc.setWindowOpenHandler.bind(wc)
  wc.setWindowOpenHandler = (handler) => setHandler((details) => {
    const answer = handler(details)
    decisions.push({window: id, name: "window-open", url: details.url, action: answer.action})
    log(`window ${id} window-open ${bare(details.url)} ${answer.action}`)
    return answer
  })
  wc.on("did-fail-load", (_e, code, description, url, isMainFrame) => {
    if (isMainFrame) log(`window ${id} failed ${code} ${description} ${bare(url)}`)
  })
  wc.on("did-finish-load", () => log(`window ${id} loaded ${bare(wc.getURL())}`))
  wc.on("render-process-gone", (_e, details) => log(`window ${id} renderer gone ${JSON.stringify(details)}`))
  wc.on("unresponsive", () => log(`window ${id} unresponsive`))
  wc.on("responsive", () => log(`window ${id} responsive`))
  for (const name of ["will-navigate", "will-redirect", "will-frame-navigate"]) {
    wc.on(name, (e) => process.nextTick(() => {
      decisions.push({window: id, name, url: e.url, main: e.isMainFrame, prevented: e.defaultPrevented})
      log(`window ${id} ${name} ${bare(e.url)} main=${e.isMainFrame} ` +
        `initiator=${e.initiator ? `${e.initiator.processId}/${e.initiator.routingId}` : "none"} prevented=${e.defaultPrevented}`)
    }))
  }
})

app.on("child-process-gone", (_e, details) => log(`process gone ${JSON.stringify(details)}`))

// The process this one started whose command line holds `word`.
export function childOfThis(word) {
  for (const pid of readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    try {
      const stat = readFileSync(`/proc/${pid}/stat`, "utf8")
      const ppid = Number(stat.slice(stat.lastIndexOf(")") + 2).split(" ")[1])
      if (ppid === process.pid && readFileSync(`/proc/${pid}/cmdline`, "utf8").includes(word)) return Number(pid)
    } catch {
      // gone meanwhile
    }
  }
  throw new Error(`no child of the app runs ${word}`)
}

// ---- the run ----

// The proof's name: its folder, and the stem of every file it writes.
export let proof = "proof"

// The launch's end, its record written first: by the proof (nothing given),
// by quitting as the person quits ("quit"), or by the kill signal ("kill").
export function finish(code, end) {
  conclude(code)
  if (code === 0 && end === "quit") return app.quit()
  if (code === 0 && end === "kill") return process.kill(process.pid, "SIGKILL")
  app.exit(code)
}

function conclude(code) {
  write(`${proof}.txt`, `RESULT ${PHASE} ${code === 0 ? "passed" : "failed"}`)
  writeFileSync(path.join(OUT, `${proof}-${PHASE}.json`), scrubbed(record, 2))
}

// How long the app has to quit once the system ends it: its own wait for
// a clear is 5 s, and the native smoke gives the process 30 s.
const SYSTEM_QUIT_MS = 20_000

// The app ended as the system ends it, by SIGTERM to this process, which
// reaches the engine's quit natively, as app.quit from a script does not.
// The row `name` holds that the engine quits within its bound and never
// from inside its own before-quit, from which a quit is lost: on macOS
// the process then stays. That the process goes is launch.sh's: one still
// there 30 s after the signal is aborted, and launch.sh refuses that exit.
function systemEnds(name, what) {
  let inside = false
  let first = true
  let reentered = false
  const at = Date.now()
  const judge = (ok, detail) => {
    try {
      row(name, ok, what, {...detail, ms: Date.now() - at})
    } catch (e) {
      if (!(e instanceof Stop)) throw e
    }
    conclude(record.rows.every((r) => r.ok) ? 0 : 1)
  }
  // The app's own quit is the next before-quit. Judged there: with a
  // window still open the engine's quit comes turns after it.
  app.prependListener("before-quit", () => {
    if (!first) {
      reentered ||= inside
      return
    }
    first = false
    inside = true
    setImmediate(() => { inside = false })
  })
  const late = setTimeout(() => { // sleep-ok: the bound on a quit that may never come
    judge(false, {quit: false, reentered})
    app.exit(1)
  }, SYSTEM_QUIT_MS)
  app.once("quit", () => {
    clearTimeout(late)
    judge(!reentered, {quit: true, reentered})
  })
  spawn("/bin/sh", ["-c", `i=0; while kill -0 ${process.pid} 2>/dev/null; do i=$((i + 1)); [ "$i" -lt 150 ] || { kill -ABRT ${process.pid}; exit; }; sleep 0.2; done`], // sleep-ok: polls the app's process until it is gone, 30 s at the most
    {detached: true, stdio: "ignore"}).unref()
  process.kill(process.pid, "SIGTERM")
}

// Where every window stood when the proof stopped: its address without
// its fragment, its headings and its notices; never its text, which may
// show a recovery code, a passphrase or a new key.
export async function where() {
  const all = [...BrowserWindow.getAllWindows().filter((w) => !w.isDestroyed()), ...views()]
  return Promise.all(all.map(async (w) => ({
    window: w === client ? "second client" : w.getParentWindow() ? "child" : w === rail() ? "rail" : "app",
    url: bare(w.webContents.getURL()),
    shows: await Promise.race([js(w.webContents, `({headings: [...document.querySelectorAll("h1, h2")].map((h) => h.textContent.trim().slice(0, 120)),
      notices: [...document.querySelectorAll("#notice, .notice, .error, #refused-text")].map((n) => n.textContent.trim().slice(0, 240)).filter(Boolean)})`)
      .catch((e) => `unreadable: ${e.message}`), sleep(3000).then(() => "no answer")]) // sleep-ok: a bound on a page that does not answer
  })))
}

/**
 * Run the proof `name` (its folder): the production app started with
 * `options` beside startApp's own, then the phase this
 * launch is (CYFR_DESKTOP_PROOF_PHASE) of `phases`, writing
 * FIXTURE/out/NAME.txt, NAME.log and NAME-PHASE.json, and ended as the
 * phase answers (finish): "quit", "kill", or {system: [row, what]}
 * (systemEnds).
 */
export function run(name, phases, options = {}) {
  proof = name
  startApp({...options, cyfr: path.join(process.resourcesPath, "cyfr"), say: (line) => {
    said.push(line)
    // Main closes in the same turn it says either in.
    if (line.startsWith("locked: ") || line === "signed out") {
      queueMicrotask(() => closedAtLock.push([...appWindows(), ...views()].every((w) => !/^https?:/.test(w.webContents.getURL()) ||
        w.webContents.getURL().startsWith(LOOPBACK + "/rail/"))))
    }
    log(`app: ${line}`)
  }})
  if (!phases[PHASE]) throw new Error(`no phase ${PHASE}`)
  app.whenReady().then(phases[PHASE]).then((end) => end?.system ? systemEnds(...end.system)
    : finish(record.rows.every((r) => r.ok) ? 0 : 1, end), async (e) => {
    if (!(e instanceof Stop)) {
      record.stopped = e.stack ?? String(e)
      write(`${proof}.txt`, `FAIL stopped: ${e.message}`)
    }
    record.where = await where().catch((x) => String(x))
    record.processes = app.getAppMetrics().map((m) => ({pid: m.pid, type: m.type, name: m.name ?? null}))
    record.machine = machine()
    record.agents = await Promise.all(Object.keys(inputs.fronts).map(async (h) =>
      [h, [...new Set((await seen(h).catch(() => [])).map((r) => r.agent))]])).catch(() => null)
    log(`where: ${JSON.stringify(record.where)}`)
    finish(1)
  })
}
