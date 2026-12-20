// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The main process (src/app.js) itself, with Electron and the cyfr it
// starts stood in for: each window, view, session and page main makes is
// a plain object that records what main did to it, and cyfr is a child
// whose lines the test writes and whose input it reads. What a person
// meets on real pages is part D's proof; this pins main's order and its
// decisions.

import assert from "node:assert/strict"
import {EventEmitter} from "node:events"
import {existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync} from "node:fs"
import {tmpdir} from "node:os"
import path from "node:path"
import {PassThrough} from "node:stream"
import {after, mock, test} from "node:test"

import {VERSION} from "../src/process.js"
import {DEPARTURE_MS} from "../src/states.js"

// The passkey page's addresses, as cyfr composes them and as its page ends.
const SIGN_IN = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/app_sign_in.json", import.meta.url)))
// cyfr's messages to main as the contract spells them (desktop-process.json).
const PROCESS = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/desktop-process.json", import.meta.url)))
const HOME = "https://cyfr.example.com"
const ACCOUNT = "https://accounts.example.com"
const FRAGMENT = SIGN_IN.opens[1].fragment
const OPENED = `${ACCOUNT}/account/add#${FRAGMENT}`
// A CYFR's page the app's key signs in, as cyfr names it in opened.
const SIGNED = "/auth/device/complete#dGlja2V0"
const READY = "http://127.0.0.1:7340/bootstrap/#token=dG9rZW4"
const RUN_TOKEN = "dG9rZW4"
// The chooser's address as main loads it: its words, and no run token.
const CHOOSER_AT = "http://127.0.0.1:7340/bootstrap/#"
const RAIL = "http://127.0.0.1:7340/rail/#read=cmFpbHRva2Vu"
const UPDATE = "http://127.0.0.1:7340/update/#read=cmFpbHRva2Vu"
// The rail's width, at the window's left.
const RAIL_WIDTH = 72
// The rail as the foot under the page, its height, and its address with
// nobody signed in: no token, so it reads nothing.
const FOOT_HEIGHT = 48
const SIGNED_OUT_RAIL = "http://127.0.0.1:7340/rail/#read="
// What the rail's page is told it is drawn as, with each load main gives it.
const AS_LIST = "&as=list&scheme=system", AS_FOOT = "&as=foot&scheme=system"

// The passkey page's store, and the app's own pages'.
const ACCOUNT_STORE = "cyfr-account"
const RAIL_SESSION = `cyfr-app-${process.pid}`
// The sign-in, the page of an app nobody is signed in to.
const SIGN_IN_PAGE = "http://127.0.0.1:7340/"

// ---- Electron, stood in for ----

const world = {profiles: mkdtempSync(path.join(tmpdir(), "cyfr-main-test-")), profileCount: 0, nativeTheme: {themeSource: "system"}}
after(() => rmSync(world.profiles, {recursive: true, force: true}))

// A launch: on a profile of its own, or on the one the last launch left
// (`relaunch`).
function reset({relaunch = false} = {}) {
  if (!relaunch) {
    world.profile = path.join(world.profiles, String(++world.profileCount))
    world.keys = {available: true, login: 1}
  }
  world.switches = []
  world.passkeys = []
  world.nativeTheme.themeSource = "system"
  world.loads = []
  world.agents = []
  world.onScreen = false
  world.windows = []
  world.frames = []
  world.keyboard = []
  world.log = []
  world.holdPages = false
  world.heldPages = []
  world.stalled = false
  world.connections = []
  world.closingConnections = () => Promise.resolve()
  world.popups = []
  world.boxes = []
  world.messageBox = async () => ({response: 0})
  world.sessions = new Map()
  world.fetched = []
  world.scripted = []
  world.cleared = []
  world.clearing = () => Promise.resolve()
  world.spawned = []
  world.relaunched = null
  world.opened = []
  world.app.removeAllListeners()
  world.powerMonitor.removeAllListeners()
  world.quit = false
  world.endedSelf = []
  world.trace = []
  world.menus = []
  world.spawnedIn = []
  world.lockAsked = []
  world.lockHeld = false
  world.proxies = []
  world.proxying = () => Promise.resolve()
}

// A page: a window's or a view's (`owner`), in session `ses`.
class Contents extends EventEmitter {
  constructor(owner, ses) {
    super()
    this.owner = owner
    this.session = ses
    this.url = ""
    this.gone = false
    this.mainFrame = {processId: 1, routingId: owner.id, get url() { return owner.webContents.url }}
    // The pages a step back or forward shows, the one committed last.
    this.entries = []
    this.navigationHistory = {clear: () => { this.entries = this.entries.slice(-1) }}
  }
  getURL() { return this.url }
  // As the engine has it: destroyed once its destroyed event is emitted.
  isDestroyed() { return this.gone }
  async executeJavaScript(script) { world.scripted.push(script) }
  // As Electron 45 makes a load: its navigation starts within the call. A
  // load of the page shown with a fragment, the same one included, changes
  // the fragment alone. Its promise resolves once that has landed or
  // committed. Each load's user agent is recorded: the session's, or one
  // the load names.
  loadURL(url, options = {}) {
    const ses = this.session
    world.agents.push({partition: ses.partition, url, agent: options.userAgent ?? ses.getUserAgent()})
    if (/^https?:/.test(url) && !url.startsWith("http://127.0.0.1:7340/")) {
      world.loads.push({url, cookies: ses.jar.map((c) => c.value)})
    }
    const inPage = !!this.url && url.includes("#") && this.url.split("#")[0] === url.split("#")[0]
    this.emit("did-start-navigation", {url, isMainFrame: true, isSameDocument: inPage})
    this.url = url
    // A page whose answer never comes (world.stalled).
    if (world.stalled) return new Promise(() => {})
    const land = () => {
      if (inPage) return this.emit("did-navigate-in-page", {}, url, true)
      this.entries.push(url)
      this.emit("did-navigate", {}, url)
      this.emit("did-finish-load")
    }
    return new Promise((resolve) => queueMicrotask(() => {
      land()
      resolve()
    }))
  }
  reload() {
    this.reloaded = [...(this.reloaded ?? []), this.url]
    this.emit("did-start-navigation", {url: this.url, isMainFrame: true, isSameDocument: false})
    queueMicrotask(() => {
      this.emit("did-navigate", {}, this.url)
      this.emit("did-finish-load")
    })
  }
  setWindowOpenHandler(h) { this.opens = h }
  // The keyboard given to this page, in world.keyboard by its owner: the
  // page has it, as the engine says (its focus event).
  focus() {
    world.keyboard.push(this.owner.id)
    this.emit("focus")
  }
  // A view's page closed: gone from its window at once, destroyed once
  // the engine says so (end).
  close() {
    if (this.owner.destroyed) return
    this.owner.destroyed = true
    world.log.push(`closed ${this.owner.id}`)
    this.end()
  }
  // Its destroyed event: at once, or once the test lets it go (holdPages).
  end() {
    if (this.ended) return
    this.ended = true
    const gone = () => {
      this.gone = true
      this.emit("destroyed")
    }
    if (world.holdPages) world.heldPages.push(gone)
    else gone()
  }
}

// The pages held (holdPages) let go, each emitting destroyed.
const letPagesGo = () => world.heldPages.splice(0).forEach((gone) => gone())

class BrowserWindow extends EventEmitter {
  constructor(options) {
    super()
    this.id = world.windows.length + 1
    this.webContents = new Contents(this, options.webPreferences.session)
    this.options = options
    this.maximized = false
    this.destroyed = false
    world.windows.push(this)
  }
  loadURL(url) { return this.webContents.loadURL(url) }
  destroy() {
    if (this.destroyed) return
    this.destroyed = true
    world.log.push(`closed ${this.id}`)
    this.webContents.end()
    this.emit("closed")
  }
  isDestroyed() { return this.destroyed }
  isMinimized() { return false }
  show() {}
  maximize() { this.maximized = true }
  restore() {}
  focus() { this.focused = (this.focused ?? 0) + 1 }
}

// A view, in world.windows beside the windows: the rail's or the
// content's. It has no load of its own: its page has.
class WebContentsView {
  constructor(options) {
    this.id = world.windows.length + 1
    this.webContents = new Contents(this, options.webPreferences.session)
    this.options = options
    this.destroyed = false
    this.bounds = []
    world.windows.push(this)
  }
  setBounds(bounds) { this.bounds.push(bounds) }
}

// The app's one window, where the screen has it.
const AT = {x: 100, y: 50}
class BaseWindow extends EventEmitter {
  constructor(options) {
    super()
    this.options = options
    this.at = {...AT, width: options.width, height: options.height}
    this.maximized = false
    this.shown = false
    this.destroyed = false
    this.minimized = false
    this.focused = 0
    const views = []
    this.contentView = {
      children: views,
      addChildView(v) { views.push(v) },
      removeChildView(v) {
        const i = views.indexOf(v)
        if (i >= 0) views.splice(i, 1)
      }
    }
    world.frames.push(this)
  }
  getContentBounds() { return {...this.at} }
  // The person resizing it.
  resize(width, height) {
    this.at = {...this.at, width, height}
    this.emit("resize")
  }
  // The person closing it.
  close() {
    if (this.destroyed) return
    this.emit("close", {preventDefault() {}})
    this.destroy()
  }
  destroy() {
    if (this.destroyed) return
    this.destroyed = true
    this.emit("closed")
  }
  isDestroyed() { return this.destroyed }
  isMinimized() { return this.minimized }
  show() { this.shown = true }
  maximize() { this.maximized = true }
  restore() { this.minimized = false }
  focus() { this.focused++ }
  // Whether the compositor has activated it, which `activate` does as the
  // compositor does it, in a turn of its own.
  isFocused() { return this.active === true }
  activate() {
    this.active = true
    this.emit("focus")
  }
}

// What the engine calls itself, as a browser does.
const BROWSER_AGENT = SIGN_IN.user_agents.find((u) => u.name === "a browser").user_agent

function fromPartition(partition) {
  if (!world.sessions.has(partition)) {
    const ses = new EventEmitter()
    Object.assign(ses, {
      partition,
      webRequest: {onHeadersReceived(handler) { ses.received = handler },
        onBeforeSendHeaders(handler) { ses.sending = handler }, onBeforeRedirect(handler) { ses.redirecting = handler }},
      setPermissionRequestHandler(handler) { ses.permitting = handler }, setPermissionCheckHandler(handler) { ses.checking = handler },
      setDevicePermissionHandler() {},
      setDisplayMediaRequestHandler() {},
      // The cookies its pages left.
      jar: [],
      agent: BROWSER_AGENT,
      getUserAgent: () => ses.agent,
      setUserAgent(agent) { ses.agent = agent },
      // The engine's proxy setting, recorded with how many of the CYFR's
      // loads came before it; taken, or refused, as the test has it
      // (proxying).
      async setProxy(config) {
        world.proxies.push({partition, config, loadsBefore: world.loads.length})
        await world.proxying()
      },
      // Its connections closed, once the test lets them (closingConnections).
      closeAllConnections() {
        world.connections.push(partition)
        return world.closingConnections(partition)
      },
      async fetch(url) {
        world.fetched.push(url)
        throw new Error("main asks the CYFR nothing")
      },
      async clearStorageData() {
        world.cleared.push(partition)
        await world.clearing()
        ses.jar = []
      }
    })
    world.sessions.set(partition, ses)
  }
  return world.sessions.get(partition)
}

world.app = Object.assign(new EventEmitter(), {
  commandLine: {getSwitchValue: (name) => ({"screen-project": world.screen})[name] ?? "",
    hasSwitch: (name) => ({"screen-project": world.screen, quit: world.quitSwitch,
      updated: world.updatedSwitch})[name] !== undefined,
    appendSwitch: (...a) => world.switches.push(a)},
  enableSandbox() {}, configureWebAuthn: (options) => world.passkeys.push(options),
  // Taken unless another app of this account holds it (world.lockHeld).
  requestSingleInstanceLock(data) {
    world.lockAsked.push(data)
    return !world.lockHeld
  },
  relaunch(options) { world.relaunched = options },
  whenReady: () => Promise.resolve(),
  getPath(name) {
    assert.equal(name, "userData")
    return world.profile
  },
  exit(code) { world.exited = code },
  quit() {
    const event = {prevented: false, preventDefault() { this.prevented = true }}
    world.app.emit("before-quit", event)
    if (!event.prevented) world.quit = true
  }
})
world.powerMonitor = new EventEmitter()

// The system's key store: what it encrypts opens for the login that had it
// encrypted (world.keys.login) alone, while it answers (available).
const scrambled = (text) => Buffer.from(text).map((b) => b ^ 0x5a)
world.safeStorage = {
  isEncryptionAvailable: () => world.keys.available,
  encryptString: (text) => Buffer.concat([Buffer.from([world.keys.login]), scrambled(text)]),
  decryptString(sealed) {
    if (!world.keys.available || sealed[0] !== world.keys.login) throw new Error("the key store does not open this")
    return scrambled(sealed.subarray(1)).toString()
  }
}

// ---- cyfr, stood in for ----

function cyfr() {
  const child = new EventEmitter()
  Object.assign(child, {
    stdin: new PassThrough(), stdout: new PassThrough(), stderr: new PassThrough(), exitCode: null, signalCode: null, killed: false,
    kill(signal = "SIGTERM") { child.killed = signal }
  })
  child.heard = []
  // What main writes it, in the order of everything main does (log), and
  // what main tells cyfr and its input's end, in the order main does them,
  // beside what it says (world.trace): heard reads them a turn later.
  const write = child.stdin.write.bind(child.stdin)
  const end = child.stdin.end.bind(child.stdin)
  child.stdin.write = (chunk, ...rest) => {
    for (const line of String(chunk).split("\n").filter(Boolean)) {
      world.log.push(`to cyfr: ${JSON.parse(line).type}`)
      world.trace.push(`told ${JSON.parse(line).type}`)
    }
    return write(chunk, ...rest)
  }
  child.stdin.end = (...rest) => {
    world.trace.push("input ended")
    return end(...rest)
  }
  child.stdin.setEncoding("utf8")
  child.stdin.on("data", (chunk) => {
    for (const line of chunk.split("\n").filter(Boolean)) child.heard.push(JSON.parse(line))
  })
  child.say = (m) => child.stdout.write(JSON.stringify({version: VERSION, ...m}) + "\n")
  child.attempts = 0
  // A proposal, numbered as cyfr numbers them: its number.
  child.proposes = (home, fields = {}) => {
    child.say({type: "home", home, attempt: ++child.attempts, ...fields})
    return child.attempts
  }
  return child
}

// Main makes no request of its own: one it made is recorded.
function request({url}) {
  world.fetched.push(url)
  throw new Error("main asks the CYFR nothing")
}

mock.module("electron", {exports: {
  BaseWindow, BrowserWindow, WebContentsView, app: world.app,
  dialog: {
    // A message box, answered as the test has it answer (messageBox).
    showMessageBox: (parent, options) => {
      world.boxes.push({parent, options})
      return world.messageBox(parent, options)
    }},
  Menu: {setApplicationMenu: (menu) => world.menus.push(menu),
    // A menu main pops up: its items, for the test to press one, and where.
    buildFromTemplate: (items) => {
      const menu = {items, popped: [], closed: [], popup(options) { menu.popped.push(options) }, closePopup(w) { menu.closed.push(w) }}
      world.popups.push(menu)
      return menu
    }},
  nativeTheme: world.nativeTheme, powerMonitor: world.powerMonitor, safeStorage: world.safeStorage, session: {fromPartition}, net: {request},
  shell: {openExternal: async (url) => { world.opened.push(url) }}
}})
let child = null
mock.module("node:child_process", {exports: {spawn: (_program, args, options) => {
  world.spawned.push(args)
  world.spawnedIn.push(options.cwd ?? null)
  return (child = cyfr())
}}})
const {ACCOUNT_BOUND_MS, ACCOUNT_WITHIN_MS, RESTART_WAIT_MS, schemeOf, startApp} = await import("../src/app.js")

// A turn of the event loop: what main does on a line or an event is done.
const settled = () => new Promise((resolve) => setImmediate(resolve))

// The app started, its cyfr ready with the account signed in, or with nobody
// (`account` false), and the system's key store used or not (`keyStore`).
// The app started, ready signed in to an account whose list holds a CYFR,
// so the rail is the list (listed), unless the test says otherwise.
async function started({account = true, listed = account, keyStore = false, ...launch} = {}) {
  reset(launch)
  const said = []
  startApp({cyfr: "/opt/cyfr/resources/cyfr", keyStore, say: (line) => said.push(line)})
  await settled()
  child.say({type: "ready", url: READY, ...(account ? {rail: RAIL} : {}), update: UPDATE})
  if (listed) child.say({type: "listed"})
  await settled()
  return said
}

// The rail's view, which is no window of the content's.
const isRail = (w) => w.webContents.session.partition === RAIL_SESSION
const rail = () => world.windows.find((w) => isRail(w) && !w.destroyed)
const live = () => world.windows.filter((w) => !w.destroyed && !isRail(w))
const isAccount = (w) => w.webContents.session.partition === ACCOUNT_STORE
const content = () => live().find((w) => !isAccount(w) && w.webContents.url.startsWith("http"))
// The passkey's page: a live view in the account store.
const passkeyPage = () => live().find(isAccount)
// Every store kept on disk main has made.
const stores = () => [...world.sessions.keys()].filter((p) => p.startsWith("persist:"))
// What main sent cyfr since its first message (store).
const answers = () => child.heard.filter((m) => m.type !== "store")
const frame = () => world.frames.at(-1)

// A navigation of `w`'s top frame to `url`, asked for by its top frame.
function navigate(w, url, how = "will-navigate") {
  const event = {url, isMainFrame: true, initiator: w.webContents.mainFrame, prevented: false,
    preventDefault() { this.prevented = true }}
  w.webContents.emit(how, event)
  return event
}

// The CYFR sending `w`'s top frame on to `url`.
const redirected = (w, url) => navigate(w, url, "will-redirect")

// cyfr's answer to main's lock, or its own lock, all that follows done.
async function saysLocked(message = {home: HOME}) {
  child.say({type: "locked", ...message})
  await settled()
  await settled()
}

// Nothing of the person's sign-in was touched.
function signedNobodyOut() {
  assert.deepEqual(world.fetched, [], "no request of main's own")
  assert.deepEqual(world.scripted, [], "no script run in a page")
  assert.deepEqual(world.cleared, [], "nothing cleared")
}

// cyfr committing `home`, as its last proposal: in the app with the page main
// loads, which signs the app's pages in there, and on the box's screen with
// none.
function saysOpened(home = HOME, attempt = child.attempts) {
  child.say({type: "opened", home, attempt, ...(world.onScreen ? {} : {url: home + SIGNED})})
}

// cyfr proposing `home`, and committing it once main answered home-ready:
// whether it did.
async function opens(home = HOME) {
  const attempt = child.proposes(home)
  await settled()
  await settled()
  if (!child.heard.some((m) => m.type === "home-ready" && m.home === home && m.attempt === attempt)) return false
  saysOpened(home)
  await settled()
  await settled()
  return true
}

// The CYFR at HOME opened in the app, and its page, which the ticket's goes
// on to, showing. What opening took is forgotten by the stand-in.
async function signedIn() {
  const said = await started()
  assert.ok(await opens())
  assert.equal(content().webContents.url, HOME + SIGNED)
  await give(content())
  assert.equal(content().webContents.url, HOME + "/")
  world.cleared = []
  world.loads = []
  return said
}

// The content window given HOME, by the CYFR's own page or the device's, and
// its page loaded.
async function give(w) {
  navigate(w, HOME + "/")
  w.webContents.loadURL(HOME + "/")
  await settled()
}

// A press on the rail: a navigation of its top frame to `url`, asked for
// by the rail's own page.
const press = (url) => navigate(rail(), url)
const select = (home) => press(`http://127.0.0.1:7340/rail/select?cyfr=${encodeURIComponent(home)}`)
// The leaves cyfr has heard.
const leaves = () => child.heard.filter((m) => m.type === "leave")

// Turns enough for a departure's teardown and its answer to be done.
async function turns(n = 4) {
  for (let i = 0; i < n; i++) await settled()
}

// The CYFR open left by selecting `home` on the rail, and cyfr's left
// said: the chooser connecting to it shows.
async function departsFor(home) {
  assert.ok(select(home).prevented, "a press on the rail loads nothing")
  await settled()
  child.say({type: "left", id: leaves().at(-1).id})
  await turns()
  assert.equal(content().webContents.url, CHOOSER_AT + "on=app&connect=" + encodeURIComponent(home))
}

test("an interrupted Connect, through main: a proposal a lock ended gives way to the next, a committed one to none", async () => {
  const said = await started()
  child.proposes(HOME)
  await settled()
  assert.deepEqual(child.heard.at(-1), {version: VERSION, type: "home-ready", home: HOME, attempt: 1})
  child.say({type: "locked"})
  await settled()
  await settled()
  child.proposes(HOME)
  await settled()
  assert.deepEqual(child.heard.filter((m) => m.type === "home-ready").length, 2, "the same CYFR proposed again")
  assert.ok(!child.killed, said.join("\n"))
  saysOpened()
  child.proposes("https://bob.example")
  await settled()
  assert.ok(child.killed, "another proposal after a committed CYFR ends cyfr")
})

test("the chooser's address says it is the app's, by main's word, and cyfr is started with no flag", async () => {
  await started()
  assert.deepEqual(world.spawned, [["desktop-serve"]])
  assert.equal(content().webContents.url, CHOOSER_AT + "on=app")
})

test("the computer's lock and sleep leave everything as it was", async () => {
  await signedIn()
  const page = content()
  for (const signal of ["lock-screen", "suspend", "shutdown"]) world.powerMonitor.emit(signal)
  await settled()
  assert.ok(!page.destroyed, "the page stays")
  assert.equal(page.webContents.url, HOME + "/")
  assert.ok(!child.heard.some((m) => m.type === "lock"), "cyfr is not told to lock")
  signedNobodyOut()
})

test("a page the CYFR sends to its sign-in page is closed, and the chooser, once that CYFR is left, connects to it again and forgets nothing", async () => {
  for (const [name, how, url] of [["the CYFR's redirect", "will-redirect", HOME + "/login?error=signed_out"], ["the page's own navigation", "will-navigate", HOME + "/login"]]) {
    await signedIn()
    const page = content()
    page.webContents.url = HOME + "/threads"
    assert.ok(navigate(page, url, how).prevented, name)
    assert.ok(page.destroyed, name)
    await settled()
    assert.deepEqual(child.heard.at(-1), {version: VERSION, type: "leave", id: 1}, name)
    assert.ok(!child.heard.some((m) => m.type === "lock"), `${name}: the account stays signed in`)
    child.say({type: "left", id: 1})
    await turns()
    const chooser = content()
    assert.equal(chooser.webContents.url, CHOOSER_AT + "on=app&connect=" + encodeURIComponent(HOME), name)
    assert.ok(navigate(chooser, HOME + "/login").prevented, "no CYFR's page by the chooser's own navigation: main alone loads it")
    signedNobodyOut()
  }
})

test("a CYFR that sends the app's ticket itself to its sign-in page is left there, and nothing is asked of it again", async () => {
  await started()
  assert.ok(await opens())
  const page = content()
  assert.ok(!redirected(page, HOME + "/login?error=refused").prevented)
  await turns()
  assert.ok(!page.destroyed)
  assert.deepEqual(leaves(), [])
})

test("the content's session is memory's alone and new at every lock", async () => {
  await signedIn()
  const first = content().webContents.session.partition
  assert.doesNotMatch(first, /^persist:/)
  await saysLocked()
  const next = content().webContents.session.partition
  assert.doesNotMatch(next, /^persist:/)
  assert.notEqual(next, first)
})

test("the device's session ending forgets the content's storage, and the chooser waits until it is forgotten", async () => {
  await signedIn()
  const page = content()
  let cleared
  world.clearing = () => new Promise((resolve) => { cleared = resolve })
  await saysLocked({})
  assert.ok(page.destroyed, "closed at once")
  assert.deepEqual(world.cleared, [page.webContents.session.partition])
  assert.equal(content(), undefined, "no chooser while it is being forgotten")
  assert.ok(!child.heard.some((m) => m.type === "lock"), "nothing sent back")
  cleared()
  await settled()
  assert.equal(content().webContents.url, CHOOSER_AT + "on=app")
})

// Two CYFRs on one host, on two ports.
const PORT_A = "https://cyfr.example.com"
const PORT_B = "https://cyfr.example.com:8443"

// The CYFR at `home` opened and `who` signed in there: its session, which
// holds the cookie its pages left.
async function signsIn(home, who) {
  assert.ok(await opens(home))
  const ses = content().webContents.session
  ses.jar = [...ses.jar, {name: "_cyfr_key", value: who}]
  return ses
}

test("each CYFR opens in a session of its own, of memory alone, and the same one again in another: no page meets what one before it left", async () => {
  for (const [from, to] of [[PORT_A, PORT_B], ["https://localhost:4000", "http://localhost:4000"], [HOME, "https://bob.example"]]) {
    await started()
    const first = await signsIn(from, "ada")
    await departsFor(to)
    const second = await signsIn(to, "bea")
    await departsFor(from)
    assert.ok(await opens(from))
    const again = content().webContents.session
    assert.equal(new Set([first, second, again]).size, 3, to)
    assert.deepEqual(world.loads, [from, to, from].map((home) => ({url: home + SIGNED, cookies: []})), `${to}: each by the page cyfr names alone`)
    assert.deepEqual(world.cleared, [], "nothing cleared on a switch")
    assert.deepEqual(stores(), [], `${to}: nothing of either kept on disk`)
  }
})

test("a proposal is answered home-ready at once, and nothing of that CYFR loads until cyfr commits it, when main loads the page it names where the chooser showed", async () => {
  await started()
  const chooser = content()
  child.proposes(PORT_B)
  await settled()
  assert.deepEqual(answers(), [{version: VERSION, type: "home-ready", home: PORT_B, attempt: 1}])
  for (const url of [PORT_B + "/", PORT_B + "/login", PORT_B + "/auth/device/complete/x"]) {
    assert.ok(navigate(chooser, url).prevented, url)
  }
  saysOpened(PORT_B)
  await settled()
  await settled()
  assert.deepEqual(world.loads, [{url: PORT_B + SIGNED, cookies: []}])
  assert.equal(content(), chooser, "in the content's view")
  assert.deepEqual(stores(), [], "nothing kept on disk")
  assert.deepEqual(world.cleared, [])
})

test("the CYFR's page main loads takes the chooser's place in the app: its view holds no chooser a step back would show", async () => {
  await started()
  assert.ok(await opens())
  await turns()
  assert.deepEqual(content().webContents.entries, [HOME + SIGNED])
})

test("overlapping proposals are each answered at once for their own CYFR, and the one committed opens alone", async () => {
  await started()
  for (const home of [PORT_A, PORT_B, PORT_A]) child.proposes(home)
  await settled()
  await settled()
  assert.deepEqual(answers(), [PORT_A, PORT_B, PORT_A].map((home, i) =>
    ({version: VERSION, type: "home-ready", home, attempt: i + 1})))
  saysOpened(PORT_A, 3)
  await settled()
  await settled()
  assert.ok(!child.killed)
  assert.deepEqual(world.loads, [{url: PORT_A + SIGNED, cookies: []}])
})

// ---- the account: the app's one sign-in ----

// The passkey's page, opened by cyfr as opening `id` in place of the sign-in.
async function signingIn(id = 1, url = OPENED) {
  await started({account: false})
  child.say({type: "account", id, url})
  await settled()
  const v = passkeyPage()
  assert.equal(v?.webContents.url, url)
  return v
}
// What cyfr heard of the passkey's page.
const told = () => child.heard.filter((m) => m.type.startsWith("account-"))
const failedOf = (id) => [{version: VERSION, type: "account-failed", id}]
// The page's own change of its address to `url`, loading nothing, as the
// engine reports it.
function landsAt(w, url) {
  w.webContents.emit("did-start-navigation", {url, isMainFrame: true, isSameDocument: true})
  w.webContents.url = url
  w.webContents.emit("did-navigate-in-page", {}, url, true)
}
const ANSWER = `${ACCOUNT}/account/add#${SIGN_IN.dones[0].fragment}`
// The sign-in shown anew where the passkey's page was: a view of its own,
// alone over the rail's foot in the app's window, the whole width.
function signInShown(why) {
  const shown = content()
  assert.equal(shown?.webContents.url, SIGN_IN_PAGE, why)
  assert.deepEqual(frame().contentView.children.filter((v) => v !== rail()), [shown], `${why}: in the passkey page's place`)
  assert.deepEqual(shown.bounds.at(-1), {x: 0, y: 0, width: 1280, height: 860 - FOOT_HEIGHT}, why)
}
// The rail as the foot under the page, across the window.
const footBounds = {x: 0, y: 860 - FOOT_HEIGHT, width: 1280, height: FOOT_HEIGHT}

// One foot, the rail's, is under the sign-in and under the Connect page while
// the account's list holds no CYFR; once it holds one the rail is the list at
// the window's left. The rail stays one view throughout.
test("with nobody signed in the sign-in shows over the rail's foot; signed in, the chooser over that foot until the list holds a CYFR, then beside the list; signed out, the sign-in over the foot again, everything else closed", async () => {
  await started({account: false})
  const signIn = content(), foot = rail()
  assert.equal(signIn.webContents.url, SIGN_IN_PAGE)
  assert.equal(foot?.webContents.url, SIGNED_OUT_RAIL + AS_FOOT, "the foot, which reads nothing")
  assert.deepEqual(new Set(frame().contentView.children), new Set([signIn, foot]))
  assert.deepEqual([signIn.bounds.at(-1), foot.bounds.at(-1)], [{x: 0, y: 0, width: 1280, height: 860 - FOOT_HEIGHT}, footBounds])
  child.say({type: "signed-in", rail: RAIL})
  await settled()
  assert.ok(signIn.destroyed)
  assert.equal(rail(), foot, "the same view")
  assert.equal(foot.webContents.url, RAIL + AS_FOOT)
  const chooser = content()
  assert.equal(chooser.webContents.url, CHOOSER_AT + "on=app")
  assert.deepEqual([chooser.bounds.at(-1), foot.bounds.at(-1)], [{x: 0, y: 0, width: 1280, height: 860 - FOOT_HEIGHT}, footBounds],
    "over the foot, the list holding none")
  child.say({type: "listed"})
  await settled()
  assert.deepEqual([chooser.bounds.at(-1), foot.bounds.at(-1)], [{x: RAIL_WIDTH, y: 0, width: 1280 - RAIL_WIDTH, height: 860},
    {x: 0, y: 0, width: RAIL_WIDTH, height: 860}], "beside the list, the page kept")
  assert.equal(foot.webContents.url, RAIL + AS_LIST, "and its page told it is the list, its read token with it")
  assert.equal(content(), chooser)
  child.say({type: "unlisted"})
  await settled()
  assert.deepEqual([chooser.bounds.at(-1), foot.bounds.at(-1)], [{x: 0, y: 0, width: 1280, height: 860 - FOOT_HEIGHT}, footBounds],
    "the last CYFR forgotten, over the foot again, the page kept")
  assert.equal(foot.webContents.url, RAIL + AS_FOOT, "and its page told it is the foot")
  child.say({type: "listed"})
  await settled()
  assert.ok(await opens())
  press("http://127.0.0.1:7340/rail/update")
  await settled()
  const page = content(), update = updateWindow()
  const confirmation = confirmationOpened(page)
  assert.ok(update)
  child.say({type: "signed-out"})
  await settled()
  assert.ok([page, update, confirmation].every((w) => w.destroyed), "the CYFR, its confirmation and Update CYFR closed")
  assert.equal(rail(), foot, "the rail's view stays, as the foot")
  assert.deepEqual([foot.webContents.url, foot.bounds.at(-1)], [SIGNED_OUT_RAIL + AS_FOOT, footBounds])
  assert.equal(world.frames.length, 1, "in the one window")
  assert.equal(content().webContents.url, SIGN_IN_PAGE)
  assert.notEqual(content().webContents.session, page.webContents.session)
  assert.deepEqual(content().bounds.at(-1), {x: 0, y: 0, width: 1280, height: 860 - FOOT_HEIGHT})
  assert.ok(!child.killed)
})

test("the passkey's page opens at the address cyfr names in the app's window, in place of the sign-in, in a store of its own in memory; a second in its place, and another address ends cyfr", async () => {
  await started({account: false})
  const signIn = content()
  child.say({type: "account", id: 1, url: OPENED})
  await settled()
  const first = passkeyPage()
  assert.equal(first?.webContents.url, OPENED)
  assert.deepEqual(frame().contentView.children.filter((v) => v !== rail()), [signIn, first], "over the sign-in, which stays as it stands")
  assert.ok(!signIn.destroyed)
  assert.deepEqual(first.bounds.at(-1), {x: 0, y: 0, width: 1280, height: 860 - FOOT_HEIGHT}, "over the content, the rail's foot under it")
  assert.equal(world.frames.length, 1, "in the one window")
  assert.ok(!world.windows.some((w) => w instanceof BrowserWindow), "no window of its own")
  assert.equal(first.webContents.session.partition, ACCOUNT_STORE)
  assert.equal(typeof first.webContents.session.received, "function", "its session has the account's rules")
  assert.deepEqual(stores(), [], "nothing kept on disk")
  const again = `${ACCOUNT}/account/add#${SIGN_IN.opens[0].fragment}`
  child.say({type: "account", id: 2, url: again})
  await settled()
  assert.ok(first.destroyed, "one at a time")
  assert.equal(passkeyPage().webContents.url, again)
  assert.deepEqual(frame().contentView.children.filter((v) => v !== rail()), [signIn, passkeyPage()])
  assert.deepEqual(told(), [], "main's own close tells nothing")
  for (const url of [`https://evil.example/elsewhere#${FRAGMENT}`, `${ACCOUNT}/account/sign#${FRAGMENT}`, `${ACCOUNT}/account/recover#${FRAGMENT}`,
    HOME + "/"]) {
    await started({account: false})
    child.say({type: "account", id: 1, url})
    await settled()
    assert.equal(passkeyPage(), undefined, url)
    assert.ok(child.killed, url)
  }
})

// The page asks for the passkey as it opens, and the engine asks only for a
// page that holds the keyboard.
test("the passkey's page holds the keyboard as it shows, again once its page has loaded, and whenever the app's window gains focus", async () => {
  await started({account: false})
  world.keyboard = []
  world.stalled = true
  child.say({type: "account", id: 1, url: OPENED})
  await settled()
  const v = passkeyPage()
  assert.deepEqual(world.keyboard, [v.id], "as it shows, before its page has come")
  v.webContents.emit("did-finish-load")
  assert.deepEqual(world.keyboard, [v.id, v.id], "once its page has loaded")
  frame().activate()
  assert.deepEqual(world.keyboard, [v.id, v.id, v.id], "the app's window focused")
})

test("an account message while somebody is signed in opens nothing, at the chooser and with a CYFR open", async () => {
  for (const at of [started, signedIn]) {
    await at()
    const page = content()
    child.say({type: "account", id: 1, url: OPENED})
    await settled()
    assert.equal(passkeyPage(), undefined)
    assert.ok(!world.sessions.has(ACCOUNT_STORE))
    assert.ok(!page.destroyed && !child.killed, "nothing else changes")
  }
})

test("no page opens the passkey's page: a link of a CYFR's page to its address, in its window or a new one, opens none", async () => {
  await signedIn()
  const page = content()
  assert.ok(navigate(page, OPENED).prevented)
  assert.ok(redirected(page, OPENED).prevented)
  const framed = {url: OPENED, isMainFrame: true, initiator: {processId: 9, routingId: 9}, prevented: false, preventDefault() { this.prevented = true }}
  page.webContents.emit("will-navigate", framed)
  assert.ok(framed.prevented, "a frame asking the top frame")
  assert.equal(page.webContents.opens({url: OPENED}).action, "deny")
  await settled()
  assert.equal(passkeyPage(), undefined)
  assert.equal(live().length, 1, "no window at all")
  assert.ok(!world.sessions.has(ACCOUNT_STORE))
  assert.equal(page.webContents.url, HOME + "/")
  assert.deepEqual(world.opened, [OPENED], "a new window is the person's browser's, which is no app's")
})

// Each way the passkey page's top frame reaches a page, as the pinned engine
// reports it: the events it raises, in order, for a navigation to `url`.
const ENGINE = {
  "a history move": (_w, url) => [["did-start-navigation", {url, isMainFrame: true, isSameDocument: false}]],
  "a move within the page's history": (_w, url) => [["did-start-navigation", {url, isMainFrame: true, isSameDocument: true}],
    ["did-navigate-in-page", {}, url, true]],
  "a reload by main": (_w, url) => [["did-start-navigation", {url, isMainFrame: true, isSameDocument: false}]],
  "a reload by the page": (w, url) => [["did-start-navigation", {url, isMainFrame: true, isSameDocument: false}],
    ["will-frame-navigate", pageNavigation(w, url)], ["will-navigate", pageNavigation(w, url)]],
  "a redirect": (w, url) => [["will-redirect", pageNavigation(w, url)]],
}
// Those of `raised` by which main can refuse the navigation of a top frame
// before its request is sent.
const asked = (raised) => raised.filter(([name]) => ["will-navigate", "will-redirect"].includes(name)).map(([, event]) => event)
function pageNavigation(w, url) {
  return {url, isMainFrame: true, initiator: w.webContents.mainFrame, prevented: false, preventDefault() { this.prevented = true }}
}

test("however the passkey's page reaches another address, it is refused and the view closes, which cyfr is told once, and the sign-in shows anew; its own address stays", async () => {
  const refused = {
    "another attempt's fragment": `${ACCOUNT}/account/add#${SIGN_IN.opens[2].fragment}`,
    "the recovery page, with its fragment": `${ACCOUNT}/account/recover#${FRAGMENT}`,
    "no fragment": `${ACCOUNT}/account/add`,
    "another origin": `https://evil.example/account/add#${FRAGMENT}`,
    "another path": `${ACCOUNT}/account/sign#${FRAGMENT}`,
    "a query": `${ACCOUNT}/account/add?next=x#${FRAGMENT}`,
    "a CYFR's page": HOME + "/login",
  }
  for (const [how, events] of Object.entries(ENGINE)) {
    for (const [why, url] of Object.entries(refused)) {
      const v = await signingIn(6)
      const raised = events(v, url)
      for (const [name, ...args] of raised) v.webContents.emit(name, ...args)
      await settled()
      assert.ok(asked(raised).every((event) => event.prevented), `${how}, ${why}: nothing of it is requested`)
      assert.ok(v.destroyed, `${how}, ${why}: the view closed`)
      assert.deepEqual(told(), failedOf(6), `${how}, ${why}`)
      signInShown(`${how}, ${why}`)
    }
    const v = await signingIn()
    const raised = events(v, OPENED)
    for (const [name, ...args] of raised) v.webContents.emit(name, ...args)
    await settled()
    assert.ok(asked(raised).every((event) => !event.prevented), how)
    assert.ok(!v.destroyed, `${how} of its own address: the view stays`)
    assert.deepEqual(frame().contentView.children.filter((x) => x !== rail()), [content(), v], how)
    assert.deepEqual(told(), [], how)
    // Its load finishes, as the engine's does, so no limit it began runs on
    // into the tests after.
    v.webContents.emit("did-finish-load")
  }
})

test("a frame of the passkey's page loads nothing and ends nothing, and its page opens no window", async () => {
  const v = await signingIn()
  for (const url of [OPENED, "https://evil.example/"]) {
    const event = {...pageNavigation(v, url), isMainFrame: false}
    v.webContents.emit("did-start-navigation", {url, isMainFrame: false, isSameDocument: false})
    v.webContents.emit("will-frame-navigate", event)
    assert.ok(event.prevented, url)
    assert.equal(v.webContents.opens({url}).action, "deny", url)
  }
  await settled()
  assert.ok(!v.destroyed)
  assert.deepEqual([told(), world.opened], [[], []])
})

test("the passkey page's ending, done or none, reaches cyfr whole and once, from its change of its own address alone, and the sign-in shows in its place", async () => {
  for (const {name, fragment} of [...SIGN_IN.dones, ...SIGN_IN.nones]) {
    const v = await signingIn(3)
    // The sign-in's view it took the place of, kept under it.
    const signIn = world.windows.find((w) => !w.destroyed && w.webContents.url === SIGN_IN_PAGE)
    const ending = `${ACCOUNT}/account/add#${fragment}`
    v.webContents.emit("did-start-navigation", {url: ending, isMainFrame: true, isSameDocument: true})
    v.webContents.emit("did-navigate", {}, ending)
    v.webContents.emit("did-navigate-in-page", {}, ending, false)
    v.webContents.emit("did-finish-load")
    signIn.webContents.emit("did-navigate-in-page", {}, ending, true)
    await settled()
    assert.deepEqual(told(), [], `${name}: not its start, a document's, a frame's or another view's`)
    assert.ok(!v.destroyed, name)
    landsAt(v, ending)
    landsAt(v, ending)
    await settled()
    assert.deepEqual(told(), [{version: VERSION, type: "account-done", id: 3, fragment}], name)
    assert.ok(v.destroyed, name)
    signInShown(`${name}: for cyfr to say what follows`)
    assert.equal(content(), signIn, `${name}: the one it was opened from, with what its page keeps`)
  }
})

test("an ending is cyfr's only from the view of the opening still live: a load of it, a view replaced and one closed tell none", async () => {
  // A load of an ending's address is no ending: the view closes.
  for (const how of ["will-navigate", "will-redirect"]) {
    const v = await signingIn(2)
    assert.ok(navigate(v, ANSWER, how).prevented, how)
    await settled()
    assert.deepEqual(told(), failedOf(2), how)
  }
  const old = await signingIn(1)
  child.say({type: "account", id: 2, url: OPENED})
  await settled()
  landsAt(old, ANSWER)
  await settled()
  assert.deepEqual(told(), [], "the view replaced")
  landsAt(passkeyPage(), ANSWER)
  await settled()
  assert.deepEqual(told(), [{version: VERSION, type: "account-done", id: 2, fragment: SIGN_IN.dones[0].fragment}], "the live one, under its own number")
  for (const [why, ends] of [["signed in since", () => child.say({type: "signed-in", rail: RAIL})],
    ["signed out since", () => child.say({type: "signed-out"})]]) {
    const v = await signingIn(1)
    ends()
    await settled()
    landsAt(v, ANSWER)
    await settled()
    assert.deepEqual(told(), [], why)
  }
})

test("the passkey's page lost or not loaded tells cyfr account-failed once and shows the sign-in in its place, and main's own close tells nothing", async () => {
  for (const [why, ends] of [
    ["lost", (v) => v.webContents.emit("render-process-gone", {}, {reason: "killed"})],
    ["not loaded", (v) => fails(v, OPENED, -105)]
  ]) {
    const v = await signingIn(8)
    ends(v)
    await turns()
    assert.ok(v.destroyed, why)
    ends(v)
    await turns()
    assert.deepEqual(told(), failedOf(8), why)
    signInShown(why)
    assert.deepEqual(world.boxes, [], `${why}: what it means is the sign-in's to say`)
    assert.ok(!child.killed, why)
  }
  for (const [why, ends] of Object.entries({
    "signed in": () => child.say({type: "signed-in", rail: RAIL}),
    "signed out": () => child.say({type: "signed-out"}),
    "another opening": () => child.say({type: "account", id: 9, url: OPENED}),
    "the app's window closed": () => frame().close(),
    "the app quit": () => world.app.quit(),
    "cyfr gone": () => child.emit("exit", 1, null)
  })) {
    const v = await signingIn(8)
    ends()
    await turns()
    assert.ok(v.destroyed, why)
    assert.deepEqual(told(), [], why)
  }
})

// The person can always leave the passkey's page, whatever it draws: Escape,
// pressed on it, and main's bound each end it at the none of its attempt.
test("the passkey's page the person leaves by Escape, or left open past its bound, ends at none for its attempt, and the sign-in it was opened from shows again", async () => {
  const none = SIGN_IN.nones.find((n) => n.attempt === SIGN_IN.opens[0].attempt).fragment
  const escape = (key, type = "keyDown") => {
    const event = {prevented: false, preventDefault() { this.prevented = true }}
    passkeyPage().webContents.emit("before-input-event", event, {type, key})
    return event
  }
  for (const stalled of [false, true]) {
    await started({account: false})
    world.stalled = stalled
    const signIn = content()
    child.say({type: "account", id: 4, url: OPENED})
    await settled()
    const v = passkeyPage()
    assert.ok(!escape("Enter").prevented && !escape("Escape", "keyUp").prevented, "another key, or Escape let go, is the page's")
    await settled()
    assert.deepEqual(told(), [], "nothing ends")
    assert.ok(escape("Escape").prevented, "Escape is main's")
    await settled()
    assert.ok(v.destroyed)
    assert.deepEqual(told(), [{version: VERSION, type: "account-done", id: 4, fragment: none}], `stalled ${stalled}`)
    signInShown(`Escape, stalled ${stalled}`)
    assert.equal(content(), signIn, "the sign-in it was opened from")
  }
  await started({account: false})
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    world.stalled = false
    child.say({type: "account", id: 5, url: OPENED})
    await settled()
    const v = passkeyPage()
    v.webContents.emit("did-finish-load")
    mock.timers.tick(ACCOUNT_BOUND_MS - 1)
    await settled()
    assert.deepEqual([v.destroyed, told()], [false, []], "within its bound")
    mock.timers.tick(1)
    await settled()
    assert.deepEqual([v.destroyed, told()], [true, [{version: VERSION, type: "account-done", id: 5, fragment: none}]], "past its bound")
    signInShown("past its bound")
  } finally {
    mock.timers.reset()
  }
})

// An opening that came to nothing is no sign-out, whatever ended it: the
// sign-in it stood over shows again, and cyfr's word that its page has
// something to say of it (not-signed-in, as the contract spells it) loads
// that page again in the same view, in the same session, so what the page
// holds, the proof its forms carry, serves the next press. A sign-out
// replaces it.
test("an opening that came to nothing shows the same sign-in again, loaded anew in place at cyfr's word; a sign-out replaces it", async () => {
  const {message} = PROCESS.go_to_main.find((v) => v.message.type === "not-signed-in")
  const endings = {
    "no passkey used": (v) => landsAt(v, `${ACCOUNT}/account/add#${SIGN_IN.nones[0].fragment}`),
    "Escape": (v) => v.webContents.emit("before-input-event", {preventDefault() {}}, {type: "keyDown", key: "Escape"}),
    "a page lost": (v) => v.webContents.emit("render-process-gone", {}, {reason: "killed"})
  }
  for (const [why, end] of Object.entries(endings)) {
    await started({account: false})
    const signIn = content(), ses = signIn.webContents.session, loads = signIn.webContents.entries.length
    child.say({type: "account", id: 4, url: OPENED})
    await settled()
    end(passkeyPage())
    await settled()
    assert.equal(signIn.webContents.entries.length, loads, `${why}: shown as it stands`)
    const {version, ...said} = message
    assert.equal(version, VERSION)
    child.say(said)
    await settled()
    assert.deepEqual([content(), signIn.destroyed, signIn.webContents.session], [signIn, false, ses], `${why}: the same sign-in`)
    assert.deepEqual(signIn.webContents.entries.slice(loads), [SIGN_IN_PAGE], `${why}: its page loaded again`)
    signInShown(why)
  }
  const signIn = content()
  child.say({type: "signed-out"})
  await settled()
  assert.ok(signIn.destroyed, "a sign-out replaces it")
})

// The engine's word that a page is ready to show does not always come on a
// Wayland desktop, so no window waits for it (ready-to-show).
test("Update CYFR's window and main's last word each show as they are made", async () => {
  const shows = (w, what) => {
    assert.ok(w, what)
    assert.notEqual(w.options.show, false, what)
    assert.equal(w.listenerCount("ready-to-show"), 0, what)
  }
  await signedIn()
  press("http://127.0.0.1:7340/rail/update")
  await settled()
  shows(updateWindow(), "Update CYFR's")
  child.emit("exit", 1, null)
  await settled()
  shows(world.windows.find((w) => !w.destroyed && w.webContents.url.startsWith("data:text/html")), "main's last word")
})

test("a passkey's page that has not loaded in time is closed as failed and the sign-in shown, and no other", async () => {
  for (const [why, stalled, closes, heard] of [["never loaded", true, false, failedOf(8)], ["loaded", false, false, []],
    ["closed first by a sign-out", true, true, []]]) {
    await started({account: false})
    mock.timers.enable({apis: ["setTimeout"]})
    try {
      world.stalled = stalled
      child.say({type: "account", id: 8, url: OPENED})
      await turns()
      const v = passkeyPage()
      mock.timers.tick(ACCOUNT_WITHIN_MS - 1)
      await turns()
      assert.ok(!v.destroyed, why)
      assert.deepEqual(told(), [], why)
      if (closes) child.say({type: "signed-out"})
      await turns()
      mock.timers.tick(1)
      await turns()
      assert.equal(v.destroyed, stalled, why)
      assert.deepEqual(told(), heard, why)
      if (stalled) signInShown(why)
    } finally {
      mock.timers.reset()
    }
  }
})

test("the passkey page's limit begins anew with each page it loads: its own page loaded again that never comes ends it as failed", async () => {
  await started({account: false})
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    child.say({type: "account", id: 9, url: OPENED})
    await turns()
    const v = passkeyPage()
    for (const [name, ...args] of ENGINE["a reload by main"](v, OPENED)) v.webContents.emit(name, ...args)
    await turns()
    mock.timers.tick(ACCOUNT_WITHIN_MS - 1)
    // A frame's load in that page, or a move within it, begins nothing anew.
    v.webContents.emit("did-start-navigation", {url: OPENED, isMainFrame: false, isSameDocument: false})
    v.webContents.emit("did-start-navigation", {url: OPENED, isMainFrame: true, isSameDocument: true})
    await turns()
    assert.equal(v.destroyed, false, "it still has the rest of its time")
    mock.timers.tick(1)
    await turns()
    assert.deepEqual([v.destroyed, told()], [true, failedOf(9)])
    signInShown("in its place")
  } finally {
    mock.timers.reset()
  }
})

// The app's window may have taken the keyboard since the window was made.
test("Update CYFR's window is given the keyboard once its page is there", async () => {
  await signedIn()
  press("http://127.0.0.1:7340/rail/update")
  await turns()
  const w = updateWindow()
  assert.equal(w.focused, 1, "once")
  press("http://127.0.0.1:7340/rail/update")
  await turns()
  assert.equal(w.focused, 2, "and at each press that brings it forward")
})

// A page given the keyboard behind Update CYFR brings the app's window
// forward again, over it: the keyboard is Update CYFR's until it closes.
test("while Update CYFR is open the app's window gives the keyboard to it alone, and once it is closed to the part that held it", async () => {
  for (const held of ["content", "rail"]) {
    await signedIn()
    frame().activate()
    if (held === "rail") railPressed()
    await turned()
    press("http://127.0.0.1:7340/rail/update")
    await turned()
    const w = updateWindow()
    let given = w.focused
    world.keyboard = []
    frame().activate()
    assert.deepEqual([world.keyboard, w.focused], [[], ++given], "the app's window activated")
    if (held === "content") {
      rail().webContents.emit("focus")
      await turned()
      assert.deepEqual([world.keyboard, w.focused], [[], ++given], "a rail that takes it with no press")
    }
    w.destroy()
    frame().activate()
    assert.deepEqual(world.keyboard, [(held === "rail" ? rail() : content()).id], `the ${held} again, once it is closed`)
  }
})

// What a window of the app's is given the keyboard as, in world.keyboard
// beside the views' own.
const named = (w, name) => {
  w.focus = () => world.keyboard.push(name)
  return w
}

// Every road to the keyboard passes the one order: the sign-in shown again
// and a passkey's page that loads late stand under Update CYFR too.
test("a sign-in shown again, and a passkey's page that finishes its load, leave the keyboard to Update CYFR open over them", async () => {
  await started({account: false})
  child.say({type: "account", id: 1, url: OPENED})
  await settled()
  world.stalled = true
  passkeyPage().webContents.reload()
  world.stalled = false
  press("http://127.0.0.1:7340/rail/update")
  await turned()
  const w = named(updateWindow(), "update")
  world.keyboard = []
  passkeyPage().webContents.emit("did-finish-load")
  assert.deepEqual(world.keyboard, ["update"], "the passkey's page loaded")
  passkeyPage().webContents.emit("render-process-gone", {}, {reason: "killed"})
  await settled()
  child.say({type: "not-signed-in"})
  await settled()
  assert.ok(!world.keyboard.includes(content().id), "the sign-in shown again")
  w.destroy()
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, [content().id], "its own once Update CYFR is closed")
})

// A confirmation holds the keyboard before Update CYFR does, whichever of
// them came first, and Update CYFR before the page.
test("a confirmation's window keeps the keyboard over Update CYFR, and gives it back to it as it closes", async () => {
  await signedIn()
  const page = content()
  press("http://127.0.0.1:7340/rail/update")
  await turned()
  const update = named(updateWindow(), "update")
  const opened = named(confirmationOpened(page), "confirmation")
  world.keyboard = []
  rail().webContents.emit("focus")
  await turned()
  frame().activate()
  update.webContents.emit("did-finish-load")
  press("http://127.0.0.1:7340/rail/update")
  await turned()
  assert.deepEqual([...new Set(world.keyboard)], ["confirmation"], "the rail, the app's window, and a press for Update CYFR")
  opened.destroy()
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, ["update"])
  update.destroy()
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, [page.id])
})

// A one step's window holds nothing while it is hidden, and the keyboard
// from when it shows.
test("a one step shown as the ordinary confirmation keeps the keyboard it was given, a rail's focus told after it too", async () => {
  await signedIn()
  const page = content()
  press("http://127.0.0.1:7340/rail/update")
  await turned()
  named(updateWindow(), "update")
  page.webContents.opens({url: "http://127.0.0.1:7340/confirm?ref=cfm_1&one=1"})
  const opened = named(new BrowserWindow({webPreferences: {session: page.webContents.session}}), "confirmation")
  page.webContents.emit("did-create-window", opened)
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, ["update"], "hidden, it holds nothing")
  world.keyboard = []
  rail().webContents.emit("focus")
  opened.webContents.getTitle = () => "CYFR"
  opened.webContents.emit("did-finish-load")
  await turned()
  assert.deepEqual([...new Set(world.keyboard)], ["confirmation"])
})

// As the update it started opens the app again, both windows come up at once.
test("the app the update opened again gives the keyboard to Update CYFR, and to the sign-in once it is closed", async () => {
  world.updatedSwitch = ""
  try {
    await started({account: false})
    await settled()
    const w = updateWindow()
    const given = w.focused
    world.keyboard = []
    frame().activate()
    assert.deepEqual([world.keyboard, w.focused], [[], given + 1])
    w.destroy()
    frame().activate()
    assert.deepEqual(world.keyboard, [content().id])
  } finally {
    world.updatedSwitch = undefined
  }
})

test("a load of the passkey's page given up, or a frame's that failed, ends nothing", async () => {
  const v = await signingIn()
  fails(v, OPENED, -3)
  fails(v, ACCOUNT + "/frame", -106, false)
  await turns()
  assert.ok(!v.destroyed)
  assert.deepEqual(told(), [])
})

// By its user agent the account service's page knows the app: the product is
// the passkey page's store's alone, so no CYFR's page, which a CYFR writes,
// and no other page of the app ever loads as the app's.
test("the passkey's page alone names the app in its user agent, once: no content, rail, Update, confirmation or message page does", async () => {
  const v = await signingIn()
  child.say({type: "account", id: 2, url: OPENED})
  await settled()
  child.say({type: "signed-in", rail: RAIL})
  await settled()
  assert.ok(await opens())
  await give(content())
  press("http://127.0.0.1:7340/rail/update")
  await settled()
  const confirmation = confirmationOpened(content())
  confirmation.webContents.loadURL("http://127.0.0.1:7340/confirm?ref=cfm_1")
  child.emit("exit", 1, null)
  await settled()
  const agentOf = (url) => world.agents.filter((l) => l.url.startsWith(url)).map((l) => l.agent)
  const named = SIGN_IN.user_agents.find((u) => u.app).user_agent
  assert.deepEqual(agentOf(OPENED), [named, named], "the passkey's page, opened twice")
  assert.equal(v.webContents.session.getUserAgent(), named)
  for (const url of [SIGN_IN_PAGE, CHOOSER_AT, HOME + SIGNED, HOME + "/", RAIL, UPDATE, "http://127.0.0.1:7340/confirm", "data:text/html"]) {
    const agents = agentOf(url)
    assert.ok(agents.length > 0, `${url} loaded`)
    assert.ok(agents.every((agent) => agent === BROWSER_AGENT), `${url}: ${agents}`)
  }
  for (const [partition, ses] of world.sessions) {
    assert.equal(ses.getUserAgent().includes("CYFR-App"), partition === ACCOUNT_STORE, partition)
  }
  assert.equal(world.app.userAgentFallback, undefined, "nor the engine's own")
})

// ---- the wrapping key: the system's key store ----

const keyFile = () => path.join(world.profile, "wrapping-key")
// The app launched, and the first message its cyfr got.
async function storeOf(launch) {
  await started({keyStore: true, ...launch})
  assert.equal(world.trace[0], "told store", "main's first message")
  assert.equal(child.heard.filter((m) => m.type === "store").length, 1, "once")
  return child.heard[0]
}

test("the first message cyfr gets is the wrapping key, 32 random bytes the system's key store keeps encrypted, the same at the next start", async () => {
  const first = await storeOf()
  assert.deepEqual(Object.keys(first), ["version", "type", "key"])
  assert.match(first.key, /^[A-Za-z0-9_-]{43}$/)
  assert.equal(Buffer.from(first.key, "base64url").length, 32)
  const kept = readFileSync(keyFile())
  assert.ok(!kept.includes(first.key) && !kept.includes(Buffer.from(first.key, "base64url")), "never in the clear")
  assert.equal(world.safeStorage.decryptString(kept), first.key, "as the key store alone opens it")
  if (process.platform !== "win32") assert.equal(statSync(keyFile()).mode & 0o777, 0o600)
  assert.deepEqual(await storeOf({relaunch: true}), first, "the same at the next start")
  assert.deepEqual(readFileSync(keyFile()), kept)
  assert.notEqual((await storeOf()).key, first.key, "another person's is another")
})

test("a wrapping key the system's key store opens no more, or that is none, is drawn anew, and the new one kept", async () => {
  for (const [why, spoil] of [["another login's", () => { world.keys.login++ }], ["a file cut short", () => writeFileSync(keyFile(), "")],
    ["something that is no key", () => writeFileSync(keyFile(), world.safeStorage.encryptString("not a key"))]]) {
    const first = await storeOf()
    spoil()
    const next = await storeOf({relaunch: true})
    assert.match(next.key, /^[A-Za-z0-9_-]{43}$/, why)
    assert.notEqual(next.key, first.key, why)
    assert.deepEqual(await storeOf({relaunch: true}), next, `${why}: kept from then on`)
  }
})

test("with the system's key store not answering cyfr gets no key and the file is left as it is, for the store to open once it answers", async () => {
  const none = {version: VERSION, type: "store"}
  const first = await storeOf()
  const kept = readFileSync(keyFile())
  world.keys.available = false
  assert.deepEqual(await storeOf({relaunch: true}), none)
  assert.deepEqual(readFileSync(keyFile()), kept)
  world.keys.available = true
  assert.deepEqual(await storeOf({relaunch: true}), first)
  reset()
  world.keys.available = false
  assert.deepEqual(await storeOf({relaunch: true}), none, "at the first start")
  assert.ok(!existsSync(keyFile()), "nothing written")
})

test("a key that could not be kept is none cyfr is given, and the app says so", async () => {
  reset()
  writeFileSync(world.profile, "")
  const said = await started({keyStore: true, relaunch: true})
  assert.deepEqual(child.heard[0], {version: VERSION, type: "store"})
  assert.ok(said.includes("the system's key store kept no key for this app"), said.join("; "))
})

// The app started on each system as a person starts it, with no switch:
// this test's path reads as one on Windows.
async function onEachSystem(check) {
  const platform = Object.getOwnPropertyDescriptor(process, "platform"), argv = process.argv
  for (const system of ["darwin", "win32", "linux"]) {
    Object.defineProperty(process, "platform", {...platform, value: system})
    process.argv = argv.slice(0, 1)
    try {
      reset()
      startApp({cyfr: "/opt/cyfr/resources/cyfr", say: () => {}})
      await settled()
      child.say({type: "ready", url: READY, update: UPDATE})
      await settled()
      check(system)
    } finally {
      Object.defineProperty(process, "platform", platform)
      process.argv = argv
    }
  }
}

// With its port taken cyfr ends before it reads its first message, and the
// write of it then fails, after main has gone on.
test("a cyfr that ended before it read what main wrote it is told by its own sentence, and by no error of main's", async () => {
  reset()
  const said = []
  startApp({cyfr: "/opt/cyfr/resources/cyfr", keyStore: true, say: (line) => said.push(line)})
  await settled()
  child.stdin.emit("error", Object.assign(new Error("write EPIPE"), {code: "EPIPE"}))
  child.stderr.write("Error: another program holds 127.0.0.1:7340\n")
  await settled()
  child.emit("exit", 1, null)
  await settled()
  assert.deepEqual(said, ["cyfr ended: another program holds 127.0.0.1:7340"])
})

test("on macOS and Windows the app keeps its key under the system's key store by itself, and on Linux it asks that store nothing", () =>
  onEachSystem((system) => {
    const uses = system !== "linux"
    assert.equal(child.heard[0].type, "store", system)
    assert.equal("key" in child.heard[0], uses, system)
    assert.equal(existsSync(keyFile()), uses, system)
  }))

// The passkeys Safari has, and none kept in the app beside them: with both,
// the engine asks the app which to use. Only macOS has the setting.
test("on macOS the app takes the system's own passkeys alone", () =>
  onEachSystem((system) => assert.deepEqual(world.passkeys, system === "darwin" ? [{platformPasskeys: true}] : [], system)))

// ---- the rail ----

test("the rail shows ready's rail address in a memory session of its own, at the window's left, the content beside it as it is resized", async () => {
  await started()
  const r = rail()
  assert.deepEqual(world.agents.filter((a) => a.url.startsWith("http://127.0.0.1:7340/rail/")).map((a) => a.url),
    [RAIL + AS_FOOT, RAIL + AS_LIST], "ready's, then the list as cyfr says it holds a CYFR, each with the read token: the second may come before the first committed")
  assert.equal(r.webContents.session.partition, RAIL_SESSION)
  assert.equal(typeof r.webContents.session.received, "function", "its session has the rules every page's has")
  assert.equal(world.frames.length, 1, "one window")
  const f = frame()
  assert.deepEqual([f.options.minWidth, f.options.minHeight], [360, 480], "never so small that the list or the foot cannot fit")
  const chooser = content()
  assert.deepEqual(f.contentView.children, [r, chooser])
  assert.deepEqual(r.bounds.at(-1), {x: 0, y: 0, width: RAIL_WIDTH, height: 860})
  assert.deepEqual(chooser.bounds.at(-1), {x: RAIL_WIDTH, y: 0, width: 1280 - RAIL_WIDTH, height: 860})
  f.resize(1000, 700)
  assert.deepEqual(r.bounds.at(-1), {x: 0, y: 0, width: RAIL_WIDTH, height: 700})
  assert.deepEqual(chooser.bounds.at(-1), {x: RAIL_WIDTH, y: 0, width: 1000 - RAIL_WIDTH, height: 700})
  assert.ok(await opens())
  assert.deepEqual(f.contentView.children, [r, chooser], "the CYFR opens where the chooser showed")
  await departsFor(PORT_B)
  const next = content()
  assert.notEqual(next, chooser)
  assert.deepEqual(next.bounds.at(-1), {x: RAIL_WIDTH, y: 0, width: 1000 - RAIL_WIDTH, height: 700}, "a new view takes the same place")
  assert.deepEqual(f.contentView.children, [r, next], "the view before taken out")
  assert.ok(chooser.webContents.isDestroyed(), "and its page closed")
})

test("a ready with no Update CYFR, or with another address for it or for the rail, ends cyfr", async () => {
  for (const extra of [{}, {rail: "http://127.0.0.1:7340/bootstrap/#read=cmFpbHRva2Vu", update: UPDATE}, {rail: RAIL},
    {rail: RAIL, update: "http://127.0.0.1:7340/rail/#read=cmFpbHRva2Vu"}, {update: "http://127.0.0.1:7340/rail/#read=cmFpbHRva2Vu"}]) {
    reset()
    startApp({cyfr: "/opt/cyfr/resources/cyfr", keyStore: false, say: () => {}})
    await settled()
    child.say({type: "ready", url: READY, ...extra})
    await settled()
    assert.ok(child.killed, JSON.stringify(extra))
    assert.equal(rail(), undefined, JSON.stringify(extra))
    assert.equal(content(), undefined, JSON.stringify(extra))
    assert.ok(live().some((w) => decodeURIComponent(w.webContents.url).includes("CYFR stopped")), JSON.stringify(extra))
  }
})

// Update CYFR's window: the app's own store's window at its page.
const updateWindow = () => world.windows.find((w) => isRail(w) && !w.destroyed && w.webContents.url.startsWith("http://127.0.0.1:7340/update/"))
const sent = (type) => child.heard.filter((m) => m.type === type)

test("Update CYFR opens from the rail's foot in a window of the app's own store over the CYFR open, which stays; a second press brings it forward", async () => {
  await signedIn()
  const page = content()
  const e = press("http://127.0.0.1:7340/rail/update")
  await settled()
  assert.ok(e.prevented, "the rail's press loads nothing")
  const u = updateWindow()
  assert.ok(u, "Update CYFR's window opened")
  assert.equal(u.webContents.url, UPDATE)
  assert.equal(u.webContents.session.partition, RAIL_SESSION, "in the app's own store, never a CYFR's")
  assert.equal(u.options.parent, frame(), "over the app's window")
  assert.equal(content(), page, "the CYFR open stays as it is")
  assert.ok(!page.destroyed)
  assert.deepEqual(leaves(), [], "nothing is left")
  const count = world.windows.length
  press("http://127.0.0.1:7340/rail/update")
  await settled()
  assert.equal(world.windows.length, count, "a second press opens no second window")
  assert.equal(updateWindow(), u)
})

test("Update CYFR's yes is sent as update with the offer its page names, from its own page alone; its Close and its close are told to cyfr", async () => {
  await signedIn()
  press("http://127.0.0.1:7340/rail/update")
  await settled()
  const u = updateWindow()
  for (const no of [HOME + "/", "http://127.0.0.1:7340/update/start", "http://127.0.0.1:7340/update/start?offer=3&target=9.9.9",
    "http://127.0.0.1:7340/", "http://127.0.0.1:7340/bootstrap/#token=x"]) {
    assert.ok(navigate(u, no).prevented, no)
  }
  assert.ok(redirected(u, "http://127.0.0.1:7340/update/start?offer=3").prevented)
  await settled()
  assert.deepEqual(sent("update"), [], "no load and no redirect of its says yes")
  assert.ok(navigate(content(), "http://127.0.0.1:7340/update/start?offer=3").prevented, "the CYFR's page")
  assert.ok(navigate(rail(), "http://127.0.0.1:7340/update/start?offer=3").prevented, "the rail")
  await settled()
  assert.deepEqual(sent("update"), [], "no other page says yes")
  assert.ok(navigate(u, "http://127.0.0.1:7340/update/start?offer=3").prevented, "the yes loads nothing")
  await settled()
  assert.deepEqual(sent("update"), [{version: VERSION, type: "update", offer: 3}])
  assert.ok(navigate(u, "http://127.0.0.1:7340/update/close").prevented)
  await settled()
  assert.ok(u.destroyed, "Close closes it")
  assert.deepEqual(sent("update-closed"), [{version: VERSION, type: "update-closed"}])
  press("http://127.0.0.1:7340/rail/update")
  await settled()
  updateWindow().destroy()
  await settled()
  assert.equal(sent("update-closed").length, 2, "the window's own close is told too")
})

test("the app the update opened again (--updated) opens Update CYFR on its record as cyfr is ready, over the chooser, and only then", async () => {
  reset()
  world.updatedSwitch = ""
  try {
    startApp({cyfr: "/opt/cyfr/resources/cyfr", keyStore: false, say: () => {}})
    await settled()
    child.say({type: "ready", url: READY, rail: RAIL, update: UPDATE})
    await settled()
    assert.equal(updateWindow()?.webContents.url, UPDATE + "&updated=1", "Update CYFR opened by itself, on the update's record")
    assert.ok(content().webContents.url.startsWith(CHOOSER_AT), "beside the chooser")
  } finally {
    world.updatedSwitch = undefined
  }
  reset()
  startApp({cyfr: "/opt/cyfr/resources/cyfr", keyStore: false, say: () => {}})
  await settled()
  child.say({type: "ready", url: READY, rail: RAIL, update: UPDATE})
  await settled()
  assert.equal(updateWindow(), undefined, "opened plainly, it opens nothing by itself")
})

test("Update CYFR closes as the cyfr that served it ends: a press of the rail's foot then opens the next cyfr's", async () => {
  await signedIn()
  press("http://127.0.0.1:7340/rail/update")
  await settled()
  const prior = updateWindow()
  assert.ok(prior && !prior.destroyed)
  const old = child
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    select(PORT_B)
    await turns()
    mock.timers.tick(DEPARTURE_MS)
    await turns()
    old.emit("exit", null, "SIGKILL")
    await turns()
    assert.ok(prior.destroyed, "the old cyfr's window is closed with it")
    const next = UPDATE.replace(/=.*/, "=bmV3")
    child.say({type: "ready", url: READY, rail: RAIL, update: next})
    await turns()
    press("http://127.0.0.1:7340/rail/update")
    await turns()
    assert.equal(updateWindow().webContents.url, next, "the next cyfr's page, with its own read token")
  } finally {
    mock.timers.reset()
  }
})

// The rail's page lost is loaded again in its view at its address, told what
// it is drawn as, as main tells it with every load.
test("a rail whose page is lost is loaded again at its address, as the list or as the foot", async () => {
  for (const [launch, as] of [[{listed: false}, AS_FOOT], [{}, AS_LIST]]) {
    await started(launch)
    const r = rail()
    const loads = () => world.agents.filter((a) => a.url.startsWith("http://127.0.0.1:7340/rail/")).length
    const before = loads()
    r.webContents.emit("render-process-gone", {}, {reason: "killed"})
    await turns()
    assert.deepEqual([rail(), r.webContents.url, loads()], [r, RAIL + as, before + 1], as)
  }
})

test("a navigation of the rail that is no press, a redirect or a frame's among them, is refused and does nothing", async () => {
  await signedIn()
  const page = content()
  const r = rail()
  const at = r.webContents.url
  const views = world.windows.length
  for (const url of ["https://evil.example/", HOME + "/", "http://127.0.0.1:7340/rail/", "http://127.0.0.1:7340/bootstrap/",
    "http://127.0.0.1:7340/rail/select?cyfr=nonsense", "http://127.0.0.1:7340/rail/connect?x=1", "http://127.0.0.1:7340/rail/account?x=1",
    "http://127.0.0.1:7340/rail/name?cyfr=" + encodeURIComponent(PORT_B),
    // This box is the box's screen's alone, and names nothing.
    "http://127.0.0.1:7340/rail/box", "http://127.0.0.1:7340/rail/box?cyfr=" + encodeURIComponent(PORT_B)]) {
    assert.ok(press(url).prevented, url)
  }
  const to = "http://127.0.0.1:7340/rail/select?cyfr=" + encodeURIComponent(PORT_B)
  assert.ok(redirected(r, to).prevented, "a redirect keeps the rail's top frame as its initiator and is no press")
  const asked = (over) => {
    const event = {url: to, isMainFrame: true, initiator: r.webContents.mainFrame, prevented: false,
      preventDefault() { this.prevented = true }, ...over}
    r.webContents.emit(event.isMainFrame ? "will-navigate" : "will-frame-navigate", event)
    return event
  }
  assert.ok(asked({initiator: {processId: 9, routingId: 9}}).prevented, "asked by another frame")
  assert.ok(asked({isMainFrame: false}).prevented, "a frame of the rail's")
  await turns()
  assert.ok(!page.destroyed, "the CYFR stays open")
  assert.equal(world.windows.length, views, "nothing opened")
  assert.deepEqual(leaves(), [])
  assert.ok(!child.heard.some((m) => m.type === "name"))
  assert.deepEqual(world.popups, [])
  assert.equal(r.webContents.url, at)
  assert.deepEqual(world.loads, [], "nothing loaded")
})

test("a press on the rail at the chooser shows the chooser at once: connecting to the CYFR selected, or at Connect", async () => {
  await started()
  const at = (url, then) => {
    const before = content()
    assert.ok(press(url).prevented, url)
    assert.ok(before.destroyed, `${url}: its view replaced`)
    assert.equal(content().webContents.url, CHOOSER_AT + "on=app" + then, url)
    assert.doesNotMatch(content().webContents.session.partition, /^persist:/, url)
  }
  at("http://127.0.0.1:7340/rail/select?cyfr=" + encodeURIComponent(PORT_B), "&connect=" + encodeURIComponent(PORT_B))
  at("http://127.0.0.1:7340/rail/connect", "&way=add")
  const before = content()
  assert.ok(press("http://127.0.0.1:7340/rail/setup").prevented, "Set up is the Connect page's own: no press of the rail's")
  assert.equal(content(), before)
  await settled()
  assert.deepEqual(leaves(), [], "nothing open, nothing left")
  assert.deepEqual(world.cleared, [])
})

test("selecting the CYFR open on the rail brings the window forward and leaves nothing", async () => {
  await signedIn()
  const page = content()
  const focused = frame().focused
  assert.ok(select(HOME).prevented)
  await turns()
  assert.ok(!page.destroyed)
  assert.equal(frame().focused, focused + 1)
  assert.deepEqual(leaves(), [])
})

// ---- a departure: the CYFR open left for another ----

test("a departure closes every page of the CYFR at once, then has cyfr leave, and shows the next chooser only once cyfr left and those pages and their connections ended", async () => {
  for (const last of ["left", "parted"]) {
    await signedIn()
    const page = content()
    const opened = confirmationOpened(page)
    const store = page.webContents.session.partition
    world.holdPages = true
    const connections = []
    world.closingConnections = () => new Promise((end) => connections.push(end))
    world.log = []
    assert.ok(select(PORT_B).prevented, last)
    assert.ok(page.destroyed && opened.destroyed, `${last}: closed at once`)
    assert.deepEqual(world.log, [`closed ${opened.id}`, `closed ${page.id}`, "to cyfr: leave"], `${last}: leave only after its pages closed`)
    await settled()
    assert.deepEqual(leaves(), [{version: VERSION, type: "leave", id: 1}], last)
    assert.equal(content(), undefined, `${last}: no chooser at once`)
    if (last === "parted") {
      child.say({type: "left", id: 1})
      await turns()
      assert.equal(content(), undefined, "no chooser before the pages are gone")
    }
    assert.deepEqual(world.connections, [], `${last}: no connection closed before the pages are gone`)
    letPagesGo()
    await turns()
    assert.deepEqual(world.connections, [store], `${last}: its session's connections closed`)
    assert.equal(content(), undefined, `${last}: no chooser before the connections are closed`)
    connections.forEach((end) => end())
    await turns()
    if (last === "left") {
      assert.equal(content(), undefined, "no chooser before cyfr left")
      child.say({type: "left", id: 1})
      await turns()
    }
    assert.equal(content().webContents.url, CHOOSER_AT + "on=app&connect=" + encodeURIComponent(PORT_B), last)
    assert.notEqual(content().webContents.session.partition, store, last)
    assert.doesNotMatch(content().webContents.session.partition, /^persist:/, last)
    assert.deepEqual(world.cleared, [], `${last}: nothing of the CYFR left is forgotten`)
    assert.ok(!child.killed, last)
  }
})

test("a left of another id, a locked, and a second left change nothing of a departure", async () => {
  await signedIn()
  assert.ok(select(PORT_B).prevented)
  await turns()
  child.say({type: "left", id: 2})
  await turns()
  assert.equal(content(), undefined, "another id's left")
  await saysLocked({})
  assert.equal(content(), undefined, "the leave's own locked")
  child.say({type: "left", id: 1})
  await turns()
  const chooser = content()
  assert.equal(chooser.webContents.url, CHOOSER_AT + "on=app&connect=" + encodeURIComponent(PORT_B))
  const views = world.windows.length
  child.say({type: "left", id: 1})
  await turns()
  assert.equal(content(), chooser, "a second left")
  assert.equal(world.windows.length, views)
  assert.ok(!child.killed)
})

test("a departure cyfr does not answer in time ends that cyfr and starts a fresh one, whose ready shows the chooser saying so; the old one's lines do nothing", async () => {
  const said = await signedIn()
  const old = child
  const RAIL_2 = "http://127.0.0.1:7340/rail/#read=YW5vdGhlcg"
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    assert.ok(select(PORT_B).prevented)
    await turns()
    mock.timers.tick(DEPARTURE_MS - 1)
    await turns()
    assert.ok(!old.killed, "not before the deadline")
    assert.equal(world.spawned.length, 1)
    mock.timers.tick(1)
    await turns()
    assert.equal(old.killed, "SIGKILL", "the cyfr that did not let go is killed outright")
    assert.equal(world.spawned.length, 1, "no fresh one while the old one holds the port")
    assert.ok(said.some((line) => /did not let go/.test(line)), said.join("; "))
    old.say({type: "left", id: 1})
    old.say({type: "ready", url: READY, rail: RAIL, update: UPDATE})
    old.proposes(PORT_A)
    old.exitCode = null
    old.emit("exit", null, "SIGKILL")
    await turns()
    assert.deepEqual(world.spawned, [["desktop-serve"], ["desktop-serve"]], "a fresh one once the old one exited")
    assert.notEqual(child, old)
    assert.equal(content(), undefined, "nothing of the old one's lines")
    assert.ok(!live().some((w) => w.webContents.url.startsWith("data:")), "and its exit ends nothing")
    assert.deepEqual(answers(), [], "nothing answered to them")
    assert.equal(child.heard.length, 1, "and the fresh one given its key as the first was (store)")
    child.say({type: "ready", url: READY, rail: RAIL_2, update: UPDATE})
    await turns()
    assert.equal(content().webContents.url, CHOOSER_AT + "on=app&notice=unleft", "no connect: it resumes none")
    assert.equal(rail().webContents.url, RAIL_2 + AS_FOOT, "the rail of the fresh one, which holds no list until it says so")
    child.say({type: "listed"})
    await turns()
    assert.equal(rail().webContents.url, RAIL_2 + AS_LIST, "and then the list")
    assert.equal(world.frames.length, 1, "in the same window")
    assert.deepEqual(world.cleared, [])
  } finally {
    mock.timers.reset()
  }
})

test("a killed cyfr that never exits is given RESTART_WAIT_MS, then a fresh one starts all the same; none once the app is ending", async () => {
  for (const quit of [false, true]) {
    await signedIn()
    const old = child
    mock.timers.enable({apis: ["setTimeout"]})
    try {
      select(PORT_B)
      await turns()
      mock.timers.tick(DEPARTURE_MS)
      await turns()
      assert.equal(old.killed, "SIGKILL")
      if (quit) {
        world.app.emit("before-quit", {preventDefault() {}})
        await turns()
      }
      mock.timers.tick(RESTART_WAIT_MS - 1)
      await turns()
      assert.equal(world.spawned.length, 1, "not before the wait is up")
      mock.timers.tick(1)
      await turns()
      assert.equal(world.spawned.length, quit ? 1 : 2, quit ? "none once the app is ending" : "a fresh one, the wait up")
    } finally {
      mock.timers.reset()
    }
  }
})

test("a departure that ended in time leaves its deadline doing nothing", async () => {
  await signedIn()
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    await departsFor(PORT_B)
    const chooser = content()
    mock.timers.tick(DEPARTURE_MS)
    await turns()
    assert.ok(!child.killed)
    assert.equal(world.spawned.length, 1)
    assert.equal(content(), chooser)
  } finally {
    mock.timers.reset()
  }
})

// ---- Forget, in a row's menu on the rail ----

const menuOf = (home) => `http://127.0.0.1:7340/rail/menu?cyfr=${encodeURIComponent(home)}&name=${encodeURIComponent("Una's")}`
const forgets = () => child.heard.filter((m) => m.type === "forget")
const FORGET = "Forget this CYFR on this computer"
const choose = (menu, label) => menu.items.find((i) => i.label === label).click()

test("Forget in a row's menu has cyfr forget that CYFR only once the person confirmed it; Cancel, or a dialog that failed, forgets nothing", async () => {
  await started()
  for (const [name, answer, forgot] of [["Cancel", () => ({response: 1}), false],
    ["a dialog that failed", () => Promise.reject(new Error("no")), false], ["Forget", () => ({response: 0}), true]]) {
    let answered
    world.messageBox = () => new Promise((resolve) => { answered = resolve })
    assert.ok(press(menuOf(PORT_B)).prevented, name)
    const menu = world.popups.at(-1)
    assert.deepEqual(menu.popped, [{window: frame()}], `${name}: over the app's window`)
    assert.deepEqual(menu.items.map((i) => i.label), ["Rename", FORGET], name)
    choose(menu, FORGET)
    const {parent, options} = world.boxes.at(-1)
    assert.equal(parent, frame(), name)
    assert.equal(options.message, "Forget Una's on this computer?", `${name}: the dialog names the CYFR as its row does`)
    assert.ok(options.detail.startsWith(`The CYFR at ${PORT_B} leaves this app's list, with its link, its name`), options.detail)
    assert.deepEqual([options.buttons, options.cancelId, options.defaultId], [["Forget", "Cancel"], 1, 1], name)
    await turns()
    assert.deepEqual(forgets(), [], `${name}: not before the dialog answers`)
    answered(answer())
    await turns()
    assert.deepEqual(forgets(), forgot ? [{version: VERSION, type: "forget", home: PORT_B}] : [], name)
  }
  assert.deepEqual(leaves(), [], "nothing open, nothing left")
  assert.deepEqual(world.cleared, [], "main has nothing of it to clear")
})

// What the rail offers, Update CYFR and Sign out among it, is reached by keys
// as by the pointer: F6 moves the keyboard from the page to the rail, the
// list or the foot, and back, as a browser's F6 moves it between its parts.
// F6 with a modifier is the page's.
test("F6 moves the keyboard from the page to the rail, as the list or as the foot, and back", async () => {
  for (const [why, launch] of [["the foot, signed out", {account: false}], ["the foot, no CYFR in the list", {listed: false}], ["the list", {}]]) {
    await started(launch)
    const page = content(), r = rail()
    const f6 = (w, over = {}) => {
      const event = {prevented: false, preventDefault() { this.prevented = true }}
      w.webContents.emit("before-input-event", event, {type: "keyDown", key: "F6", ...over})
      return event.prevented
    }
    // What the launch gave the keyboard has settled first.
    await turns()
    world.keyboard = []
    assert.ok(!f6(page, {control: true}) && !f6(page, {type: "keyUp"}), `${why}: another key's`)
    assert.ok(f6(page), why)
    await turns()
    assert.deepEqual(world.keyboard, [r.id], `${why}: the rail, which keeps it`)
    assert.ok(f6(r), why)
    assert.deepEqual(world.keyboard, [r.id, page.id], `${why}: the page again`)
    await turned()
  }
  // The passkey's page, while it shows over the sign-in, is the page.
  const v = await signingIn()
  await turns()
  world.keyboard = []
  const f6 = (w) => {
    const event = {prevented: false, preventDefault() { this.prevented = true }}
    w.webContents.emit("before-input-event", event, {type: "keyDown", key: "F6"})
    return event.prevented
  }
  assert.ok(f6(v), "the passkey's page")
  await turns()
  assert.ok(f6(rail()), "the foot")
  assert.deepEqual(world.keyboard, [rail().id, v.id], "the foot, then the passkey's page, never the sign-in under it")
  await turned()
})

test("Rename in a row's menu has the rail's own row take the name, in the page as it stands, and the name given goes to cyfr", async () => {
  await signedIn()
  const page = content()
  railPressed()
  assert.ok(press(menuOf(PORT_B)).prevented)
  world.keyboard = []
  choose(world.popups.at(-1), "Rename")
  await turned()
  assert.equal(rail().webContents.url, "http://127.0.0.1:7340/rail/#rename=" + encodeURIComponent(PORT_B), "a change of the rail's fragment")
  assert.deepEqual(world.keyboard, [rail().id], "which keeps the keyboard the person's press gave it")
  assert.deepEqual(answers().filter((m) => m.type === "name"), [], "nothing named yet")
  assert.ok(press(`http://127.0.0.1:7340/rail/name?cyfr=${encodeURIComponent(PORT_B)}&name=${encodeURIComponent("Bob's office")}`).prevented)
  await settled()
  assert.deepEqual(child.heard.at(-1), {version: VERSION, type: "name", home: PORT_B, name: "Bob's office"})
  assert.ok(!page.destroyed, "the CYFR open stays")
  assert.deepEqual(world.boxes, [], "and nothing is asked")
})

// The person at the list's foot: a menu main draws under their name, with
// Update CYFR and Sign out.
test("the person at the list's foot opens a menu under their name with Update CYFR and Sign out, which cyfr is told only once it is chosen", async () => {
  await signedIn()
  const page = content()
  assert.ok(press("http://127.0.0.1:7340/rail/account?name=" + encodeURIComponent("@ada")).prevented)
  let menu = world.popups.at(-1)
  assert.deepEqual([menu.popped, menu.items.map((i) => i.type ?? i.label), menu.items[0].enabled],
    [[{window: frame()}], ["@ada", "separator", "Update CYFR", "Sign out"], false])
  choose(menu, "Update CYFR")
  await settled()
  assert.ok(updateWindow(), "Update CYFR's window")
  assert.ok(press("http://127.0.0.1:7340/rail/account?name=" + encodeURIComponent("@ada")).prevented)
  menu = world.popups.at(-1)
  await settled()
  assert.ok(!child.heard.some((m) => m.type === "sign-out"))
  choose(menu, "Sign out")
  await settled()
  assert.deepEqual(child.heard.at(-1), {version: VERSION, type: "sign-out"})
  assert.ok(!page.destroyed, "what follows is cyfr's to say")
  child.say({type: "signed-out"})
  child.say({type: "signed-in", rail: RAIL})
  await settled()
  choose(menu, "Sign out")
  await settled()
  assert.equal(child.heard.filter((m) => m.type === "sign-out").length, 1, "a menu shown to the account before signs out none after it")
})

test("Forget of the CYFR open leaves it first: forget is sent only once cyfr left it", async () => {
  await signedIn()
  const page = content()
  press(menuOf(HOME))
  choose(world.popups.at(-1), FORGET)
  await turns()
  assert.ok(page.destroyed, "its pages closed")
  assert.deepEqual(leaves(), [{version: VERSION, type: "leave", id: 1}])
  assert.deepEqual(forgets(), [], "not while cyfr holds it")
  child.say({type: "left", id: 1})
  await turns()
  assert.deepEqual(forgets(), [{version: VERSION, type: "forget", home: HOME}])
  assert.equal(content().webContents.url, CHOOSER_AT + "on=app")
  assert.deepEqual(world.cleared, [])
})

// An answer belongs to the cyfr run that asked: a teardown begun under a
// cyfr that has ended, held past the fresh cyfr's start, releases nothing of
// the fresh run's departure and answers nobody, though the fresh run's ids
// start again at 1.
test("a teardown begun under a cyfr that has ended releases nothing of the fresh cyfr's departure of the same id", async () => {
  await signedIn()
  const held = []
  world.closingConnections = () => new Promise((end) => held.push(end))
  const old = child
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    assert.ok(select(PORT_B).prevented)
    await turns()
    const before = held.length
    assert.ok(before > 0, "the old run's teardown is held")
    mock.timers.tick(DEPARTURE_MS)
    await turns()
    assert.equal(old.killed, "SIGKILL")
    old.emit("exit", null, "SIGKILL")
    await turns()
    child.say({type: "ready", url: READY, rail: RAIL, update: UPDATE})
    await turns()
    assert.ok(await opens())
    assert.ok(select(PORT_B).prevented)
    await turns()
    assert.ok(held.length > before, "the fresh run's teardown is held too")
    assert.deepEqual(leaves().at(-1), {version: VERSION, type: "leave", id: 1}, "the fresh run's departure is id 1 again")
    child.say({type: "left", id: 1})
    await turns()
    held.slice(0, before).forEach((end) => end())
    await turns(6)
    assert.equal(content(), undefined, "the old run's teardown released nothing")
    held.slice(before).forEach((end) => end())
    await turns(6)
    assert.equal(content().webContents.url, CHOOSER_AT + "on=app&connect=" + encodeURIComponent(PORT_B), "the fresh run's own teardown does")
  } finally {
    mock.timers.reset()
  }
})

test("the engine's pending address is not the document that began a navigation", async () => {
  await signedIn()
  const page = content()
  const views = world.windows.length
  const event = {url: "https://docs.docker.com/engine/install/", isMainFrame: true, initiator: page.webContents.mainFrame, prevented: false,
    preventDefault() { this.prevented = true }}
  page.webContents.getURL = () => "http://127.0.0.1:7340/bootstrap/"
  page.webContents.emit("will-navigate", event)
  await settled()
  assert.ok(event.prevented && !page.destroyed)
  assert.equal(world.windows.length, views)
  assert.deepEqual(world.opened, [], "the CYFR's document pressed nothing of the chooser's")
  assert.deepEqual(world.loads, [])
})

// cyfr's locked over the CYFR open at PORT_A, and the forgetting ended.
async function locksAndForgets() {
  const said = await started()
  await signsIn(PORT_A, "ada at A")
  return async () => {
    await saysLocked({})
    await turns(12)
    return said
  }
}

test("what a closing page writes after the lock's clear, and a clear that fails, reach no page after it: the next content's session is new", async () => {
  for (const [why, clearing] of [["written late", () => Promise.resolve()], ["not cleared", () => Promise.reject(new Error("cookie=a-secret at /private/file"))]]) {
    const lock = await locksAndForgets()
    const ses = content().webContents.session
    world.clearing = clearing
    const said = await lock()
    ses.jar = [...ses.jar, {name: "__phoenix_flash__", domain: "cyfr.example.com", value: "late"}]
    assert.deepEqual(world.cleared, [ses.partition], why)
    assert.equal(content().webContents.url, CHOOSER_AT + "on=app", `${why}: the chooser shows`)
    assert.ok(await opens(PORT_A), why)
    assert.notEqual(content().webContents.session, ses, why)
    assert.deepEqual(world.loads.at(-1), {url: PORT_A + SIGNED, cookies: []}, why)
    assert.ok(!said.some((line) => /a-secret|private/.test(line)), said.join("; "))
  }
})

test("a response to a page the lock closed sets no cookie, and the next page's own does", async () => {
  const lock = await locksAndForgets()
  const page = content()
  await lock()
  const answered = (webContents) => {
    let out
    page.webContents.session.received({webContents, resourceType: "xhr", responseHeaders: {"set-cookie": ["a=1"]}},
      (r) => { out = r.responseHeaders })
    return out
  }
  assert.ok(page.destroyed)
  assert.equal(answered(page.webContents)["set-cookie"], undefined, "the closed page's")
  assert.equal(answered(undefined)["set-cookie"], undefined, "no page's")
  assert.deepEqual(answered(content().webContents)["set-cookie"], ["a=1"], "the page showing")
})

test("a quit the system begins is never answered from inside the engine's before-quit", async () => {
  // SIGTERM, Cmd+Q and a logout reach Browser::Quit natively: the engine
  // runs the microtasks before that event returns, and a quit made there
  // re-enters the one under way.
  for (const before of [() => {}, () => child.emit("exit", null, "SIGKILL")]) {
    await signedIn()
    before()
    await settled()
    const event = {prevented: false, preventDefault() { this.prevented = true }}
    world.app.emit("before-quit", event)
    assert.ok(event.prevented)
    for (let turn = 0; turn < 20; turn++) await Promise.resolve()
    assert.equal(world.quit, false, "not in the event's own turn")
    await settled()
    assert.equal(world.quit, true, "in the next")
  }
})

const BOUND = 5000

// Each clear of a session's storage waits for the test: its ends, in order.
function heldClears() {
  const held = []
  world.clearing = () => new Promise((end, fail) => held.push({end, fail}))
  return held
}

test("the app's end never waits without end on a lock's clear", async () => {
  await started()
  world.clearing = () => new Promise(() => {})
  assert.ok(await opens(PORT_A))
  child.say({type: "locked"})
  await settled()
  await settled()
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    world.app.emit("before-quit", {preventDefault() {}})
    await settled()
    await settled()
    mock.timers.tick(BOUND - 1)
    await settled()
    await settled()
    assert.ok(!world.quit, "it waits for what is under way")
    mock.timers.tick(1)
    await settled()
    await settled()
    assert.ok(world.quit, "and no longer")
  } finally {
    mock.timers.reset()
  }
  assert.ok(world.loads.every((l) => new URL(l.url).origin === PORT_A), "nothing of another loads")
})

test("closing the window that says cyfr stopped takes the same way out, and waits as it does", async () => {
  await signedIn()
  let cleared
  world.clearing = () => new Promise((resolve) => { cleared = resolve })
  await saysLocked()
  child.emit("exit", null, "SIGKILL")
  await settled()
  live().find((w) => w.webContents.url.startsWith("data:")).destroy()
  await settled()
  await settled()
  assert.equal(world.quit, false, "not over what is being forgotten")
  cleared()
  await settled()
  await settled()
  assert.equal(world.quit, true)
})

test("quitting waits for what a lock is forgetting", async () => {
  await signedIn()
  let cleared
  world.clearing = () => new Promise((resolve) => { cleared = resolve })
  await saysLocked()
  world.app.quit()
  // Two turns: main never quits in the turn it is free to.
  await settled()
  await settled()
  assert.equal(world.quit, false)
  cleared()
  await settled()
  await settled()
  assert.equal(world.quit, true)
})

test("cyfr's loss closes the windows, says so and signs nobody out", async () => {
  await signedIn()
  const page = content()
  child.emit("exit", null, "SIGKILL")
  await settled()
  assert.ok(page.destroyed)
  const told = live().map((w) => decodeURIComponent(w.webContents.url)).find((u) => u.startsWith("data:"))
  assert.match(told, /CYFR stopped/)
  assert.doesNotMatch(told, /sign/, "nothing about a sign-out")
  assert.ok(frame().destroyed, "the app's window closed by main")
  assert.equal(rail(), undefined, "and the rail with it")
  await settled()
  assert.equal(world.quit, false, "which is no quit: the message stands")
  signedNobodyOut()
})

test("closing the app's window, and quitting, quit and sign nobody out", async () => {
  for (const end of [() => frame().close(), () => world.app.quit()]) {
    await signedIn()
    end()
    await settled()
    await settled()
    assert.equal(world.quit, true)
    assert.deepEqual(child.heard.at(-1), {version: VERSION, type: "shutdown"})
    assert.ok(!child.heard.some((m) => m.type === "lock"))
    signedNobodyOut()
  }
})

test("a lost page is shown again in its own window, its session as it was", async () => {
  await signedIn()
  const page = content()
  page.webContents.emit("render-process-gone", {}, {reason: "killed"})
  assert.equal(page.webContents.reloaded, undefined, "not from inside the engine's report")
  await settled()
  assert.ok(!page.destroyed)
  assert.deepEqual(page.webContents.reloaded, [HOME + "/"])
  assert.ok(!child.heard.some((m) => m.type === "lock"))
  signedNobodyOut()
})

// The engine reporting that `w`'s load of `url` failed, its error page
// committed there (no did-navigate says so).
function fails(w, url, code = -106, isMainFrame = true) {
  if (isMainFrame) w.webContents.url = url
  w.webContents.emit("did-fail-load", {}, code, "", url, isMainFrame)
}

test("a CYFR's page that did not load is closed, and once that CYFR is left the chooser connects to it again, in a session of its own", async () => {
  const said = await signedIn()
  const page = content()
  fails(page, HOME + "/threads")
  await turns()
  assert.ok(page.destroyed)
  assert.deepEqual(leaves(), [{version: VERSION, type: "leave", id: 1}])
  assert.equal(content(), undefined, "no chooser before cyfr left")
  child.say({type: "left", id: 1})
  await turns()
  const chooser = content()
  assert.equal(chooser.webContents.url, CHOOSER_AT + "on=app&connect=" + encodeURIComponent(HOME), "which tries it until it answers")
  assert.notEqual(chooser.webContents.session, page.webContents.session)
  assert.ok(!child.heard.some((m) => m.type === "lock"))
  assert.ok(!said.some((line) => line.startsWith("locked:")))
  signedNobodyOut()
})

test("a frame's failed load, and a load given up, leave the page", async () => {
  await signedIn()
  const page = content()
  fails(page, HOME + "/frame", -106, false)
  fails(page, HOME + "/", -3)
  await settled()
  assert.equal(page.webContents.url, HOME + "/")
})

// What `act` has main write to its stderr.
async function printing(act) {
  const own = process.stderr.write
  let out = ""
  process.stderr.write = (chunk) => {
    out += chunk
    return true
  }
  try {
    await act()
  } finally {
    process.stderr.write = own
  }
  return out
}

test("the engine's warning of a failed load prints no fragment or query", async () => {
  await signedIn()
  const out = await printing(async () => {
    process.emitWarning("Failed to load URL: https://x.test/complete?q=a-marker#a-marker with error: ERR_EMPTY_RESPONSE", "electron")
    await settled()
    await settled()
  })
  assert.match(out, /^CYFR: warning: electron: Failed to load URL: https:\/\/x\.test with error: ERR_EMPTY_RESPONSE$/m)
  assert.doesNotMatch(out, /marker/)
  assert.equal(process.listenerCount("warning"), 1, "the app's printer alone")
})

test("every other warning still prints, its code and detail with it, by the same rule", async () => {
  await signedIn()
  const out = await printing(async () => {
    process.emitWarning("old() is deprecated", {type: "DeprecationWarning", code: "DEP0001",
      detail: "see https://x.test/why?q=a-marker#a-marker"})
    process.emitWarning("a warning of no kind of its own")
    await settled()
    await settled()
  })
  assert.match(out, /^CYFR: warning: \[DEP0001\] DeprecationWarning: old\(\) is deprecated\nsee https:\/\/x\.test$/m)
  assert.match(out, /^CYFR: warning: Warning: a warning of no kind of its own$/m)
  assert.doesNotMatch(out, /marker/)
})

test("what main says is printed by the same rule where nobody else takes it", async () => {
  reset()
  const out = await printing(async () => {
    startApp({cyfr: "/opt/cyfr/resources/cyfr", keyStore: false})
    await settled()
    child.say({type: "ready", url: READY, rail: RAIL, update: UPDATE})
    await settled()
    child.stderr.write("Error: https://x.test/auth/passkey/complete/a-marker did not answer\n")
    await settled()
    child.emit("exit", 1, null)
    await settled()
  })
  assert.match(out, /^CYFR: cyfr ended: https:\/\/x\.test did not answer$/m)
  assert.doesNotMatch(out, /marker/)
})

test("cyfr's own lines are printed whole lines at a time, with no fragment or query", async () => {
  await started()
  const out = await printing(async () => {
    child.stderr.write("Error: Get \"https://x.te")
    await settled()
    child.stderr.write("st/login?t=a-marker\": EOF\nlast, unended: https://x.test/#a-marker")
    child.stderr.end()
    await settled()
    await settled()
  })
  assert.doesNotMatch(out, /marker/)
  assert.match(out, /https:\/\/x\.test/)
  assert.match(out, /last, unended/)
})

test("the engine's logging switch in the environment is dropped as the app starts", async () => {
  process.env.ELECTRON_ENABLE_LOGGING = "1"
  await started()
  assert.equal(process.env.ELECTRON_ENABLE_LOGGING, undefined)
})

// A confirmation window the engine made for a page, opened.
function confirmationOpened(page) {
  page.webContents.opens({url: "http://127.0.0.1:7340/confirm?ref=cfm_1"})
  const opened = new BrowserWindow({webPreferences: {session: page.webContents.session}})
  page.webContents.emit("did-create-window", opened)
  return opened
}

// Its two ends: its page lost, and a load of its top frame that failed.
const CONFIRMATION_ENDS = {
  lost: (w) => w.webContents.emit("render-process-gone", {}, {reason: "killed"}),
  failed: (w) => fails(w, "http://127.0.0.1:7340/confirm?ref=cfm_1")
}

test("a confirmation window whose page is lost or failed to load closes alone, the person back on the CYFR's page", async () => {
  for (const [end, made] of Object.entries(CONFIRMATION_ENDS)) {
    await signedIn()
    const page = content()
    const opened = confirmationOpened(page)
    made(opened)
    await settled()
    assert.ok(opened.destroyed, `${end}: it closed`)
    assert.ok(!page.destroyed, end)
    assert.equal(page.webContents.reloaded, undefined, end)
    assert.ok(!child.heard.some((m) => m.type === "lock"), `${end}: nothing locked`)
  }
})

test("a second press shows the confirmation's one window, read again, and never a second", async () => {
  await signedIn()
  const page = content()
  const opened = confirmationOpened(page)
  let shown = 0
  opened.focus = () => { shown++ }
  for (const ref of ["cfm_1", "cfm_2"]) {
    const url = `http://127.0.0.1:7340/confirm?ref=${ref}`
    assert.equal(page.webContents.opens({url}).action, "deny", "no second window")
    assert.equal(opened.webContents.url, url)
  }
  assert.equal(shown, 2)
  opened.destroy()
  assert.equal(page.webContents.opens({url: "http://127.0.0.1:7340/confirm?ref=cfm_3"}).action, "allow", "once it closed, a press opens one")
})

test("a confirmation window's load given up, or a frame's that failed, leaves it open", async () => {
  await signedIn()
  const opened = confirmationOpened(content())
  fails(opened, "http://127.0.0.1:7340/confirm?ref=cfm_1", -3)
  fails(opened, "http://127.0.0.1:7340/frame", -106, false)
  await settled()
  assert.ok(!opened.destroyed)
})

test("opened and cyfr's locked read in one go leave cyfr running and the chooser ready, keeping to none", async () => {
  await started()
  child.proposes(HOME)
  await settled()
  assert.ok(navigate(content(), HOME + "/threads").prevented, "nothing of it before it is open")
  saysOpened()
  await saysLocked({})
  assert.equal(child.killed, false)
  assert.equal(content().webContents.url, CHOOSER_AT + "on=app")
  await content().webContents.loadURL("http://127.0.0.1:7340/")
  assert.ok(navigate(content(), HOME + "/threads").prevented, "as cyfr's locked names none")
  assert.ok(await opens(), "and it opens again")
})

// Being sent to sign in is a departure once its CYFR is open; before,
// nothing of that CYFR loads, and so nothing is left.
test("before its CYFR is open, being sent to sign in is refused and tells cyfr nothing", async () => {
  await started()
  child.proposes(HOME)
  await settled()
  const page = content()
  page.webContents.url = HOME + "/threads"
  assert.ok(redirected(page, HOME + "/login?error=signed_out").prevented, "nothing of it before it is open")
  await settled()
  assert.ok(!page.destroyed)
  assert.ok(!child.heard.some((m) => ["lock", "leave"].includes(m.type)), "and so no lock of it, nor a departure")
})

// The run token is main's, taken from ready's address: the chooser is
// loaded without it, and it goes, as its header, on a POST to the chooser's
// addresses that the chooser's own top document in the content's view
// makes, and on no other request; one a page named itself loses it.
test("main adds the run token to the chooser's own requests alone", async () => {
  await started()
  const chooser = content()
  assert.doesNotMatch(chooser.webContents.url, /token/, "the chooser's address holds none")
  const ses = chooser.webContents.session
  const top = chooser.webContents.mainFrame
  const bare = {"Content-Type": "application/json"}
  let id = 0
  const sent = (over = {}) => {
    let headers
    ses.sending({id: ++id, method: "POST", url: "http://127.0.0.1:7340/bootstrap/connect", webContents: chooser.webContents,
      frame: top, requestHeaders: bare, ...over}, (r) => { headers = r.requestHeaders })
    return headers
  }
  assert.deepEqual(sent(), {...bare, "Cyfr-Run": RUN_TOKEN}, "the chooser's own")
  ses.redirecting({id: id + 1})
  const other = {processId: top.processId, routingId: top.routingId + 100, url: top.url}
  for (const [why, over] of [
    ["a redirect's target", {}],
    ["a frame's", {frame: other}],
    ["another view's", {webContents: rail().webContents}],
    ["a window's of the same store", {webContents: {mainFrame: top}}],
    ["to another address", {url: HOME + "/bootstrap/connect"}],
    ["to the device's pages", {url: "http://127.0.0.1:7340/devices/approve"}],
    ["a GET", {method: "GET"}],
    ["a frame's that named the header itself", {frame: other, requestHeaders: {...bare, "cyfr-run": RUN_TOKEN}}]
  ]) {
    assert.deepEqual(sent(over), bare, why)
  }
  // The chooser's document is the one main's load of it committed: another
  // document of cyfr's in the view is not, nor is it once it changes its
  // address to the chooser's within itself; main's load of the chooser
  // makes the chooser's document again.
  await chooser.webContents.loadURL("http://127.0.0.1:7340/")
  assert.deepEqual(sent(), bare, "another document of cyfr's")
  chooser.webContents.url = "http://127.0.0.1:7340/bootstrap/"
  chooser.webContents.emit("did-navigate-in-page", {}, chooser.webContents.url, true)
  assert.deepEqual(sent(), bare, "a document that changed its address to the chooser's within itself")
  await chooser.webContents.loadURL("http://127.0.0.1:7340/bootstrap/#on=app")
  assert.deepEqual(sent(), bare, "main's load of the chooser's address into that document, which stays that document")
  await chooser.webContents.loadURL("http://127.0.0.1:7340/")
  await chooser.webContents.loadURL("http://127.0.0.1:7340/bootstrap/#on=app")
  assert.deepEqual(sent(), {...bare, "Cyfr-Run": RUN_TOKEN}, "the chooser main loaded again")
})

// The camera is the chooser's code reader's: main grants it to the top
// frame of the document its own load of the chooser committed, for video
// alone, when asked and when checked, and to nothing else it shows.
test("main grants the camera to the chooser's own document alone", async () => {
  const media = (wc, {url = wc.url, top = true, kinds = ["video"]} = {}) => {
    let granted
    wc.session.permitting(wc, "media", (g) => { granted = g }, {isMainFrame: top, requestingUrl: url, mediaTypes: kinds})
    const checked = kinds.length === 1 ? wc.session.checking(wc, "media", new URL(url).origin, {isMainFrame: top, requestingUrl: url, mediaType: kinds[0]}) : granted
    assert.equal(checked, granted, "checked as asked")
    return granted
  }
  await started()
  const chooser = content().webContents
  assert.match(chooser.url, /^http:\/\/127\.0\.0\.1:7340\/bootstrap\//)
  assert.equal(media(chooser), true, "the chooser's own")
  for (const [why, over] of [["the microphone", {kinds: ["audio"]}], ["with the microphone", {kinds: ["video", "audio"]}],
    ["a frame of it", {top: false}], ["from another of cyfr's addresses", {url: "http://127.0.0.1:7340/"}]]) {
    assert.equal(media(chooser, over), false, why)
  }
  assert.equal(media(rail().webContents), false, "the rail")
  // Another document of cyfr's in the view is not the chooser's, nor once
  // it changes its address to the chooser's within itself.
  await chooser.loadURL("http://127.0.0.1:7340/")
  chooser.url = "http://127.0.0.1:7340/bootstrap/"
  chooser.emit("did-navigate-in-page", {}, chooser.url, true)
  assert.equal(media(chooser), false, "a document that made the chooser's address its own")
  await signedIn()
  assert.equal(media(content().webContents), false, "a CYFR's page")
  assert.equal(media(content().webContents, {url: "http://127.0.0.1:7340/bootstrap/"}), false, "a CYFR's page naming the chooser's address")
})

test("cyfr's own locked naming a CYFR main never kept to leaves it keeping to none", async () => {
  await started()
  child.say({type: "locked", home: HOME})
  await settled()
  await settled()
  const chooser = content()
  assert.match(chooser.webContents.url, /^http:\/\/127\.0\.0\.1:7340\/bootstrap\//)
  assert.equal(navigate(chooser, HOME + "/threads").prevented, true)
})

test("a confirmation window loads the address it was opened for, whatever frame the engine names, and nothing else", async () => {
  await signedIn()
  const page = content()
  const url = "http://127.0.0.1:7340/confirm?ref=cfm_1"
  assert.equal(page.webContents.opens({url}).action, "allow")
  const child = new BrowserWindow({webPreferences: {session: page.webContents.session}})
  page.webContents.emit("did-create-window", child)
  const load = (to, initiator) => {
    const event = {url: to, isMainFrame: true, initiator, prevented: false, preventDefault() { this.prevented = true }}
    child.webContents.emit("will-navigate", event)
    return !event.prevented
  }
  const canvas = {processId: 1, routingId: 20} // a frame of the opener, as the engine named it
  assert.equal(load(url, canvas), true, "its first load, of the address the handler opened it for")
  assert.equal(load("http://127.0.0.1:7340/passkey?ref=pk_1", canvas), false, "a later load a frame asks for")
  assert.equal(page.webContents.opens({url: "https://evil.example/"}).action, "deny")
  await settled()
  assert.deepEqual(world.opened, ["https://evil.example/"], "the signed-in page's web link, in the person's browser")
})

// The box's screen has no system setting: the whole window is dark there,
// every page of the app's own with it.
test("the app is as the system is, light or dark, the account service's page with it; the box's screen is dark", async () => {
  await started()
  assert.equal(world.nativeTheme.themeSource, "system")
  if (process.platform !== "linux") return
  await screenStarted()
  assert.equal(world.nativeTheme.themeSource, "dark")
})

// A CYFR's page declares the ground of the mode it shows, its person's own
// choice or the system's, as its theme-color: the rail beside it is told
// that mode, so the two never stand one light and one dark.
test("the rail is told light or dark as the page beside it declares, and is the system's again with no page that says", async () => {
  await started()
  const [r, page] = [rail(), content()]
  assert.ok(r && page, "the rail and the page beside it")
  const told = () => new URL(r.webContents.url).hash.match(/scheme=(\w+)/)?.[1]
  assert.equal(told(), "system", "before the page says anything")
  page.webContents.emit("did-change-theme-color", {}, "#f0f0f0")
  assert.equal(told(), "light", "a light ground")
  page.webContents.emit("did-change-theme-color", {}, "#101010")
  assert.equal(told(), "dark", "a dark one")
  page.webContents.emit("did-change-theme-color", {}, null)
  assert.equal(told(), "system", "a page that declares none")
  for (const [color, scheme] of [["#ffffff", "light"], ["#000000", "dark"], ["", "system"], ["red", "system"], [undefined, "system"]])
    assert.equal(schemeOf(color), scheme, String(color))
})

test("a confirmation window is the app's window's own, centred over the content beside the rail", async () => {
  // The content's rectangle on the screen: the window's content area at
  // AT, less the rail.
  const over = (width, height, left) => ({width, height, x: AT.x + left + (1280 - left - width) / 2, y: AT.y + (860 - height) / 2})
  await signedIn()
  const page = content()
  const opened = page.webContents.opens({url: "http://127.0.0.1:7340/confirm?ref=cfm_1"})
  assert.equal(opened.action, "allow")
  const o = opened.overrideBrowserWindowOptions
  assert.equal(o.parent, frame())
  assert.deepEqual({x: o.x, y: o.y, width: o.width, height: o.height}, over(520, 640, RAIL_WIDTH), "beside the rail")
  assert.equal(o.webPreferences.session, page.webContents.session, "in the content's own session")
})

// The passkey page's picker, as the engine raises it for frame with the
// accounts a request offers: what it answered.
function picks(account, frame, accounts, relyingPartyId = new URL(ACCOUNT).hostname) {
  const chosen = []
  account.webContents.session.emit("select-webauthn-account", {preventDefault() {}}, {frame, relyingPartyId, accounts}, (id) => chosen.push(id))
  return chosen
}
const ADA = {credentialId: "cred-1", displayName: "@ada"}
const BO = {credentialId: "cred-2", displayName: "@bo"}

test("the account store's passkey picker answers the page of the opening live, and nothing else: one account alone, among several the person's pick", async () => {
  const account = await signingIn()
  const top = account.webContents.mainFrame
  assert.equal(account.webContents.session.listenerCount("select-webauthn-account"), 1)
  const one = picks(account, top, [ADA])
  await turns()
  assert.deepEqual(one, ["cred-1"], "the one account offered, answered")
  assert.deepEqual(world.boxes, [], "and nothing asked")
  world.messageBox = async () => ({response: 1})
  const chosen = picks(account, top, [ADA, BO])
  await turns()
  assert.deepEqual(chosen, ["cred-2"], "the person's choice among several")
  const {parent, options} = world.boxes.at(-1)
  assert.equal(parent, frame(), "asked over the app's window")
  assert.equal(options.message, "Sign in as")
  assert.deepEqual(options.buttons, ["@ada", "@bo", "Cancel"])
  world.messageBox = async (_parent, options) => ({response: options.buttons.length - 1})
  const cancelled = picks(account, top, [ADA, BO])
  await turns()
  assert.deepEqual(cancelled, [null], "Cancel")
  const asked = world.boxes.length
  const refused = {
    "another frame's": picks(account, {processId: 9, routingId: 9, url: account.webContents.url}, [ADA]),
    "another frame's, of several": picks(account, {processId: 9, routingId: 9, url: account.webContents.url}, [ADA, BO]),
    "the top frame at another address": picks(account, {processId: top.processId, routingId: top.routingId, url: "https://evil.example/"}, [ADA, BO]),
    "another relying party's": picks(account, top, [ADA, BO], "evil.example"),
    "none offered": picks(account, top, [])
  }
  await turns()
  for (const [why, answer] of Object.entries(refused)) assert.deepEqual(answer, [null], why)
  assert.equal(world.boxes.length, asked, "and asks nothing")
  // A choice made as its view closed is none, and so is one its page asks
  // after: another opening's view is not its, and a sign-out leaves none.
  let answered
  world.messageBox = () => new Promise((resolve) => { answered = resolve })
  for (const [why, closes] of [["replaced by another opening", () => child.say({type: "account", id: 2, url: OPENED})],
    ["closed by a sign-out", () => child.say({type: "signed-out"})]]) {
    const v = passkeyPage()
    const late = picks(v, v.webContents.mainFrame, [ADA, BO])
    closes()
    await settled()
    assert.ok(v.destroyed, why)
    answered({response: 0})
    const after = picks(v, v.webContents.mainFrame, [ADA])
    await turns()
    assert.deepEqual([late, after], [[null], [null]], why)
  }
  child.say({type: "account", id: 3, url: OPENED})
  await settled()
  assert.equal(passkeyPage().webContents.session.listenerCount("select-webauthn-account"), 1, "the store is given its rules once")
  for (const [partition, ses] of world.sessions) {
    if (partition !== ACCOUNT_STORE) assert.equal(ses.listenerCount("select-webauthn-account"), 0, partition)
  }
})

test("a lock over a chooser that is keeping a notice leaves the notice there, until a way on is taken from it", async () => {
  await signedIn()
  const old = child
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    select(PORT_B)
    await turns()
    mock.timers.tick(DEPARTURE_MS)
    await turns()
    old.emit("exit", null, "SIGKILL")
    await turns()
  } finally {
    mock.timers.reset()
  }
  child.say({type: "ready", url: READY, rail: RAIL, update: UPDATE})
  await turns()
  assert.match(content().webContents.url, /notice=unleft$/)
  await saysLocked({})
  assert.match(content().webContents.url, /notice=unleft$/, "kept through the lock over it")
  const chooser = content()
  assert.ok(!navigate(chooser, "http://127.0.0.1:7340/").prevented)
  chooser.webContents.loadURL("http://127.0.0.1:7340/")
  await settled()
  await saysLocked({})
  assert.doesNotMatch(content().webContents.url, /notice=/, "told once the person went on")
})

test("localhost and every name under it, a private address among them, are 127.0.0.1 alone, the app's whole run", async () => {
  await started()
  assert.deepEqual(world.switches, [["host-resolver-rules", "MAP localhost 127.0.0.1, MAP *.localhost 127.0.0.1"]])
  world.relaunched = null
  child.say({type: "home", home: "http://h-xeypbemm44chehc5.localhost:4000", attempt: 1})
  await settled()
  await settled()
  assert.equal(world.relaunched, null)
  assert.ok(child.heard.some((m) => m.type === "home-ready" && m.home === "http://h-xeypbemm44chehc5.localhost:4000" && m.attempt === 1))
})

// ---- CYFR's folder on this computer ----

// An address under the chooser's is no press: it never loads, and the app
// asks the system nothing and tells cyfr nothing of it.
test("an address under the chooser's never loads and asks nothing", async () => {
  await started()
  const w = content()
  const heard = child.heard.length
  for (const tail of ["pick?epoch=1&pick=0", "folder", "again", "signin"]) {
    assert.ok(navigate(w, "http://127.0.0.1:7340/bootstrap/" + tail).prevented, `${tail} never loads`)
  }
  await settled()
  assert.deepEqual(child.heard.slice(heard), [], "cyfr hears nothing of it")
  assert.deepEqual(world.opened, [])
  assert.equal(content(), w, "the chooser stands")
})

test("Docker's page, linked from the chooser, opens in the person's browser and never in the app's window", async () => {
  for (const page of ["https://www.docker.com/products/docker-desktop/", "https://docs.docker.com/engine/install/"]) {
    await started()
    const w = content()
    assert.ok(navigate(w, page).prevented, "the window does not go there")
    await settled()
    assert.deepEqual(world.opened, [page])
    assert.equal(content(), w)
    assert.deepEqual(world.loads, [], "nothing of it loads in the app")
  }
  await started()
  assert.ok(navigate(content(), "https://www.docker.com/").prevented)
  assert.ok(redirected(content(), "https://docs.docker.com/engine/install/").prevented)
  await settled()
  assert.deepEqual(world.opened, [], "any other page, or a redirect, opens nothing")
})

test("a web link of the CYFR's own page opens in the person's browser and no window; the chooser's page opens nothing", async () => {
  const url = "https://example.org/post?x=1"
  await signedIn()
  const before = live().length
  assert.equal(content().webContents.opens({url}).action, "deny", "no window of the app's")
  await settled()
  assert.deepEqual(world.opened, [url], "the person's browser, once, at that address")
  assert.equal(live().length, before)
  for (const other of ["file:///etc/passwd", "javascript:alert(1)", "https://ada:secret@example.org/", HOME + "/threads", "http://127.0.0.1:7340/unlock"]) {
    assert.equal(content().webContents.opens({url: other}).action, "deny", other)
  }
  await settled()
  assert.deepEqual(world.opened, [url], "nothing else")
  assert.equal(content().webContents.opens({url: ACCOUNT + "/account/devices"}).action, "deny")
  await settled()
  assert.deepEqual(world.opened, [url, ACCOUNT + "/account/devices"], "the account service's page, which Settings links to")
  await started()
  assert.equal(content().webContents.opens({url}).action, "deny")
  await settled()
  assert.deepEqual(world.opened, [], "the chooser's page opens no web link")
})

// ---- --quit: cyfr update and uninstall asking the running app to end ----

// A launch of the app with --quit, by its own command line, with another
// app of this account running (`held`) or none: its exit, what it said
// and what it asked the lock.
function quitLaunch(held) {
  const argv = process.argv
  reset()
  world.quitSwitch = ""
  world.lockHeld = held
  world.exited = undefined
  process.argv = [argv[0], "--quit"]
  const said = []
  try {
    startApp({cyfr: "/opt/cyfr/resources/cyfr", say: (line) => said.push(line)})
  } finally {
    process.argv = argv
    world.quitSwitch = undefined
  }
  return {exited: world.exited, said, asked: world.lockAsked}
}

test("the app started with --quit asks the one this account runs to end and exits 3, or exits 0 with none, starting nothing", async () => {
  for (const [held, exited, line] of [[true, 3, "the CYFR app that runs for this account was asked to quit"],
    [false, 0, "no CYFR app runs for this account"]]) {
    const launch = quitLaunch(held)
    await settled()
    assert.deepEqual(launch, {exited, said: [line], asked: [{quit: true}]}, `another running: ${held}`)
    assert.deepEqual(world.spawned, [], "no cyfr")
    assert.deepEqual(world.frames, [], "no window")
  }
  world.exited = undefined
})

test("a running app asked by a launch of --quit ends as a quit does, telling its cyfr; a plain second launch shows it", async () => {
  await started()
  const focused = frame().focused
  world.app.emit("second-instance", {}, [], "/", {})
  await settled()
  await settled()
  assert.equal(world.quit, false, "a plain second launch")
  assert.equal(frame().focused, focused + 1, "is shown")
  world.trace = []
  world.app.emit("second-instance", {}, [], "/", {quit: true})
  await settled()
  await settled()
  assert.equal(world.quit, true)
  assert.deepEqual(world.trace, ["told shutdown", "input ended"], "cyfr told, then its input ended")
})

// ---- the box's screen ----

const SCREEN = "/home/ana/cyfr"
// The screen road is Linux's alone (policy.js screenProject): on macOS and
// Windows the switch is refused, which the last test of these shows there.
const ON_LINUX = {skip: process.platform !== "linux" && "the box's screen runs on Linux alone"}
const SHELL_PAGE = "http://127.0.0.1:7340/"
// The chooser as main loads it on the box's screen, where it sets nothing up.
const SCREEN_CHOOSER = CHOOSER_AT + "on=box"

// The screen's end by the kernel, recorded: the turn it came in, and what
// main had done by then: quit or exited, and what it had told cyfr and
// said, in order, since the test last cleared world.trace.
const endSelf = () => { world.endedSelf.push({quit: world.quit, exited: world.exited, trace: [...world.trace]}) }
const sayTraced = (said) => (line) => {
  said.push(line)
  world.trace.push(`said ${line}`)
}
// What the screen's one end has done by the instant it ends: cyfr told to
// shut down, its input ended, then the sentence.
const ENDS = ["told shutdown", "input ended", "said ended: the app's process ends itself, without the toolkit's teardown"]

// The app started as the box's screen for SCREEN (or `project`), whatever
// key store the platform has, its shell said ready.
async function screenStarted(project = SCREEN) {
  reset()
  world.screen = project
  world.onScreen = true
  world.exited = undefined
  const said = []
  try {
    startApp({cyfr: "/opt/cyfr/resources/cyfr", keyStore: true, say: sayTraced(said), endSelf})
    await settled()
    if (world.exited === undefined) {
      child.say({type: "ready", url: READY, rail: RAIL, update: UPDATE})
      await settled()
    }
  } finally {
    world.screen = undefined
  }
  return said
}

test("as the box's screen the app runs the screen shell in that project, in one frameless maximized window with no menu, the rail beside the chooser", ON_LINUX, async () => {
  await screenStarted()
  assert.deepEqual(world.spawned, [["internal", "screen-shell"]])
  assert.deepEqual(world.spawnedIn, [SCREEN])
  assert.deepEqual(world.menus, [null], "no menu")
  const w = content()
  assert.equal(w.webContents.url, SCREEN_CHOOSER, "the chooser, told it is the box's")
  assert.equal(world.frames.length, 1)
  assert.equal(frame().options.frame, false)
  assert.ok(frame().maximized)
  assert.deepEqual(stores(), [], "nothing kept on disk")
  assert.deepEqual(child.heard, [], "and its shell is given no key: each CYFR's own page unlocks the device there")
  assert.ok(!existsSync(keyFile()))
  assert.equal(rail()?.webContents.url, RAIL + AS_LIST, "the rail, always visible, the list")
  assert.deepEqual(w.bounds.at(-1), {x: RAIL_WIDTH, y: 0, width: 1280 - RAIL_WIDTH, height: 860}, "the content beside it")
})

test("the box's screen asked by a launch of --quit is shown and goes on: its service is stopped instead", ON_LINUX, async () => {
  await screenStarted()
  const focused = frame().focused
  world.app.emit("second-instance", {}, [], "/", {quit: true})
  await settled()
  await settled()
  assert.deepEqual({quit: world.quit, endedSelf: world.endedSelf, focused: frame().focused}, {quit: false, endedSelf: [], focused: focused + 1})
  assert.ok(!child.heard.some((m) => m.type === "shutdown"), "cyfr goes on")
})

test("only an explicit project makes the app a screen; another switch value is refused", ON_LINUX, async () => {
  await started()
  assert.deepEqual(world.spawned, [["desktop-serve"]], "no switch, no screen")
  for (const value of ["", "cyfr", "/home/ana/../cyfr"]) {
    const said = await screenStarted(value)
    assert.equal(world.exited, 2, value)
    assert.deepEqual(world.spawned, [], value)
    assert.ok(said.some((l) => l.startsWith("refused: --screen-project")), value)
  }
  world.exited = undefined
})

// The app sets CYFR up in CYFR's folder alone, which its cyfr reads from
// the app's own environment: it starts cyfr naming no folder, and a
// --setup-project is refused as any switch the app does not take.
test("the app's cyfr is started naming no folder, and --setup-project is refused as any switch the app does not take", async () => {
  await started()
  assert.deepEqual(world.spawned, [["desktop-serve"]])
  const argv = process.argv
  for (const value of ["/home/ana/setup-here", ""]) {
    reset()
    world.exited = undefined
    process.argv = [argv[0], `--setup-project=${value}`]
    const said = []
    try {
      startApp({cyfr: "/opt/cyfr/resources/cyfr", say: (line) => said.push(line)})
    } finally {
      process.argv = argv
    }
    await settled()
    assert.equal(world.exited, 2, value)
    assert.deepEqual(said, ["refused: --setup-project is not taken"], value)
    assert.deepEqual(world.spawned, [], value)
    assert.deepEqual(world.frames, [], value)
  }
  world.exited = undefined
})

test("the screen's first page is the chooser with its rail, as a desktop's: the shell's own page instead ends the app", ON_LINUX, async () => {
  reset()
  world.screen = SCREEN
  startApp({cyfr: "/opt/cyfr/resources/cyfr", say: () => {}, endSelf})
  world.screen = undefined
  await settled()
  child.say({type: "ready", url: SHELL_PAGE})
  await settled()
  await new Promise((resolve) => setTimeout(resolve, 20))
  assert.equal(content(), undefined)
  assert.equal(world.endedSelf.length, 1, "the app ends itself")
  assert.ok(child.heard.some((m) => m.type === "shutdown"), "cyfr is shut down")
})

// On the box's screen Update CYFR opens from the rail's foot over the
// box's window, as a confirmation window does, with a CYFR open; a lock
// closes it with the page.
test("on the box's screen the rail's foot opens Update CYFR over its window, and a lock closes it", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  press("http://127.0.0.1:7340/rail/update")
  await settled()
  const u = updateWindow()
  assert.ok(u, "Update CYFR's window opened")
  assert.equal(u.options.parent, frame(), "over the box's window")
  child.say({type: "locked", home: HOME})
  await settled()
  assert.ok(u.destroyed, "a lock closes it")
  assert.equal(updateWindow(), undefined)
})

test("main's own lock on the screen, of a page lost, closes the content and its confirmation before anything is awaited, and the chooser waits for cyfr's locked", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  await give(content())
  const page = content()
  const confirmation = confirmationOpened(page)
  page.webContents.emit("render-process-gone", {}, {reason: "killed"})
  await settled()
  assert.ok(page.destroyed && confirmation.destroyed, "both closed at once")
  assert.deepEqual(child.heard.at(-1), {version: VERSION, type: "lock"}, "and cyfr told, before anything is awaited")
  await turns()
  assert.equal(content(), undefined, "no chooser before cyfr's locked")
  await saysLocked()
  assert.equal(content().webContents.url, SCREEN_CHOOSER)
  signedNobodyOut()
})

test("on the screen opened and cyfr's locked read in one go leave the chooser ready, which goes on to the device's pages and they to the CYFR", ON_LINUX, async () => {
  await screenStarted()
  child.proposes(HOME)
  await settled()
  assert.ok(navigate(content(), HOME + "/threads").prevented, "nothing of it before it is open")
  saysOpened()
  await saysLocked()
  assert.equal(child.killed, false)
  assert.equal(content().webContents.url, SCREEN_CHOOSER)
  await content().webContents.loadURL(SHELL_PAGE)
  assert.equal(navigate(content(), HOME + "/threads").prevented, false, "main keeps to the CYFR cyfr committed")
})

test("on the screen a CYFR's page that did not load gives way to the chooser in its own view and session, nothing opened from inside the engine's report", ON_LINUX, async () => {
  const said = await screenStarted()
  assert.ok(await opens())
  await give(content())
  const page = content()
  const ses = page.webContents.session
  const windows = world.windows.length
  fails(page, HOME + "/threads")
  assert.equal(page.webContents.url, HOME + "/threads", "not from inside the engine's report")
  assert.equal(world.windows.length, windows, "nothing opened from inside it either")
  await settled()
  assert.equal(content().webContents.url, SCREEN_CHOOSER + "&notice=" + encodeURIComponent("unanswered " + HOME))
  assert.ok(content() === page && !page.destroyed && world.windows.length === windows, "the same window")
  assert.equal(page.webContents.session, ses, "the same session")
  assert.ok(!child.heard.some((m) => m.type === "lock"))
  assert.ok(!said.some((line) => line.startsWith("locked:")))
  signedNobodyOut()
})

test("on the screen a lock in the turn of a failed load loads nothing into the window it closed, and shows no chooser while what it forgets is being forgotten", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  await give(content())
  const page = content()
  const held = heldClears()
  fails(page, HOME + "/threads")
  await saysLocked()
  assert.ok(page.destroyed)
  assert.equal(page.webContents.url, HOME + "/threads")
  assert.equal(content(), undefined, "no chooser while it is being forgotten")
  held.forEach(({end}) => end())
  await turns()
  assert.equal(content().webContents.url, SCREEN_CHOOSER, "nothing of the failed load told")
})

test("a lock on the screen hides the page at once and shows the chooser again, in a new session, which goes on to the device's page", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  await give(content())
  const before = content()
  const session = before.webContents.session
  child.say({type: "locked", home: HOME})
  assert.ok(before.destroyed, "hidden as locked is heard")
  await settled()
  await settled()
  const after = content()
  assert.equal(after.webContents.url, SCREEN_CHOOSER)
  assert.notEqual(after.webContents.session, session)
})

// A lock on the box's screen opens the lock page in a fresh window, and
// the chooser's move on to the device's page there can commit before the
// compositor activates that window: the keyboard goes to the content's
// page as the window is activated, whatever committed first, and never to
// the rail.
test("on the box's screen the page a lock shows takes the keyboard once its window is activated, and the rail never does", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  await give(content())
  child.say({type: "locked", home: HOME})
  await settled()
  await settled()
  const shown = content()
  assert.equal(shown.webContents.url, SCREEN_CHOOSER)
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, [shown.id], "the page shown, as the window is activated")
  // The chooser moves on to the device's page in the same view, which
  // keeps the keyboard; the window activated again gives it the page again.
  frame().activate()
  assert.deepEqual(world.keyboard, [shown.id, shown.id])
  assert.ok(!world.keyboard.includes(rail().id), "never the rail")
})

// A person's press in the rail, as the engine tells it: the rail's focus
// first, then the press (Electron's input-event).
function railPressed() {
  rail().webContents.emit("focus")
  rail().webContents.emit("input-event", {}, {type: "mouseDown"})
}
// The timers of this turn, run.
const turned = () => new Promise((resolve) => setTimeout(resolve, 5))

// A rail pressed before a lock holds the keyboard of the window the lock
// closes alone: the fresh window's keyboard is its lock page's.
test("on the box's screen a rail pressed before a lock leaves the fresh window's keyboard to the lock page", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  await give(content())
  frame().activate()
  railPressed()
  await turned()
  child.say({type: "locked", home: HOME})
  await settled()
  await settled()
  const shown = content()
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, [shown.id], "the lock page, as the fresh window is activated")
})

// A rail that takes the keyboard by itself, its page loading after the
// content's, gives it back to the page: it is no holder of the keyboard.
test("a rail that takes the keyboard with no press gives it back to the page, and is no holder of it", ON_LINUX, async () => {
  await screenStarted()
  const shown = content()
  frame().activate()
  world.keyboard = []
  rail().webContents.emit("focus")
  await turned()
  assert.deepEqual(world.keyboard, [shown.id], "given back to the page")
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, [shown.id], "the page, at the next activation")
})

// Only the content shown is recorded as the holder: a page already closed
// that tells its focus late changes nothing.
test("a closed page's focus told late does not take the holder from the rail", async () => {
  await started()
  const before = content()
  frame().activate()
  // Connect on the rail shows another chooser in the same window.
  press("http://127.0.0.1:7340/rail/connect")
  assert.notEqual(content().id, before.id)
  assert.ok(before.destroyed, "the page before is closed")
  railPressed()
  await turned()
  before.webContents.emit("focus")
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, [rail().id], "the rail, which the person pressed last")
})

// A window returned to gives the keyboard back to the part that last held
// it: a person on a row of the rail keeps their place, and one in the page
// stays there.
test("a window returned to gives the keyboard back to the rail or the page, whichever last held it", async () => {
  await started()
  assert.ok(await opens())
  const page = content()
  frame().activate()
  assert.deepEqual(world.keyboard, [page.id], "a fresh window: the page")
  // The person presses a row of the rail, which takes the keyboard, then
  // switches away and back.
  railPressed()
  await turned()
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, [rail().id], "the rail, last held")
  page.webContents.emit("focus")
  world.keyboard = []
  frame().activate()
  assert.deepEqual(world.keyboard, [page.id], "the page, last held")
})

test("on the screen a lost page locks, a failed load shows the chooser, and cyfr's end ends the app with no message", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  await give(content())
  fails(content(), HOME + "/", -106)
  await settled()
  await settled()
  assert.ok(content().webContents.url.startsWith(SCREEN_CHOOSER), "the chooser, from which the device's page tries again")
  content().webContents.emit("render-process-gone", {}, {reason: "crashed"})
  await settled()
  await settled()
  assert.ok(child.heard.some((m) => m.type === "lock"), "a lost page locks")
  child.emit("exit", 1, null)
  await settled()
  await new Promise((resolve) => setTimeout(resolve, 20))
  assert.equal(live().length, 0, "no message window")
  assert.equal(world.endedSelf.length, 1, "the app ends itself, to be started again locked")
})


// On the box's screen a lock is confirmed by the compositor's list of
// windows, every window shown at the lock closed (internal/wayland): the
// lock closes the app's window, which ends nothing of the app, and the
// locked screen's page comes up in a fresh one, whose own close is still
// the app's end.
test("on the screen a lock closes the app's window, ending nothing, and the locked page shows in a fresh one", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  await give(content())
  const before = frame()
  child.say({type: "locked"})
  await turns()
  assert.ok(before.isDestroyed(), "the window shown at the lock is closed, for the compositor to confirm the hide")
  assert.deepEqual(world.endedSelf, [], "its close ends nothing")
  assert.notEqual(frame(), before, "a fresh window")
  assert.ok(!frame().isDestroyed())
  assert.equal(content().webContents.url, SCREEN_CHOOSER, "showing the chooser, on to the locked screen's page")
  assert.equal(rail()?.webContents.url, RAIL + AS_LIST, "the rail in the fresh window too")
  assert.ok(frame().contentView.children.includes(rail()), "inside it")
  frame().emit("closed")
  await turns()
  assert.equal(world.endedSelf.length, 1, "the fresh window's own close is the app's end")
})

test("on the screen cyfr's end ends the app's process in its own turn, after its sentence, with no quit and no exit of the engine's", ON_LINUX, async () => {
  const said = await screenStarted()
  assert.ok(await opens())
  await give(content())
  const quits = []
  world.app.on("before-quit", () => quits.push("before-quit"))
  world.exited = undefined
  world.trace = []
  // The turn the line from cyfr is read in, and nothing after it: the
  // toolkit's teardown would run in a later one.
  child.emit("exit", 0, null)
  assert.deepEqual(world.endedSelf, [{quit: false, exited: undefined, trace: ["said cyfr ended: it exited (0)", ...ENDS]}],
    "ended in that turn, cyfr told and its input ended before the sentence, no quit or exit asked")
  assert.deepEqual(quits, [])
  assert.ok(said.length > 0)
})

test("on the screen the shell's ending ends the app's process once cyfr is told", ON_LINUX, async () => {
  const said = await screenStarted()
  assert.ok(await opens())
  await give(content())
  world.trace = []
  child.say({type: "ending"})
  await settled()
  assert.deepEqual(world.endedSelf, [{quit: false, exited: undefined, trace: ["said cyfr ended: the screen shell is ending", ...ENDS]}],
    "cyfr told and its input ended before the sentence")
  assert.ok(said.length > 0)
})

// Every road by which the screen's app ends is its one end: cyfr told and
// its input ended, the sentence, then the process's own end, in the turn
// the cause came in; none reaches the engine's quit, exit or relaunch. A
// route other than the one the app started on is its launcher's to start
// it on (cmd/screen.go, cyfr internal screen-app), never the app's own.
test("on the screen every end of the app is its one end, and none is the engine's quit, exit or relaunch", ON_LINUX, async () => {
  const roads = {
    "cyfr's exit": [() => child.emit("exit", 1, null), "cyfr ended: it exited (1)"],
    "the shell's ending": [() => child.say({type: "ending"}), "cyfr ended: the screen shell is ending"],
    "the system's quit": [() => world.app.quit(), null],
    "the window closed": [() => frame().emit("closed"), null],
    "a CYFR this app does not open": [() => child.say({type: "home", home: "not an address", attempt: 9}),
      "cyfr ended: it named a CYFR this app does not open"],
    "a CYFR it was not keeping to opened": [() => child.say({type: "opened", home: "https://other.example", attempt: 1}),
      "cyfr ended: it opened a CYFR this app was not keeping to"]
  }
  for (const [road, [cause, sentence]] of Object.entries(roads)) {
    await screenStarted()
    world.exited = undefined
    world.trace = []
    cause()
    await settled()
    await settled()
    assert.deepEqual(world.endedSelf, [{quit: false, exited: undefined, trace: [...(sentence ? [`said ${sentence}`] : []), ...ENDS]}], road)
    assert.equal(world.relaunched, null, road)
  }
  // Its first page not the chooser with its rail, the same.
  reset()
  world.screen = SCREEN
  startApp({cyfr: "/opt/cyfr/resources/cyfr", say: sayTraced([]), endSelf})
  world.screen = undefined
  await settled()
  world.trace = []
  child.say({type: "ready", url: READY})
  await settled()
  assert.deepEqual(world.endedSelf, [{quit: false, exited: undefined, trace: ["said cyfr ended: its first page was not the chooser", ...ENDS]}],
    "a ready without the rail")
})

test("on the screen a failed load of the shell's own page locks, and so does a confirmation lost or failed", ON_LINUX, async () => {
  await screenStarted()
  assert.ok(await opens())
  await give(content())
  let locks = child.heard.filter((m) => m.type === "lock").length
  fails(content(), SHELL_PAGE, -102)
  await settled()
  assert.equal(child.heard.filter((m) => m.type === "lock").length, locks + 1, "a failed load of the shell's page locks")
  child.say({type: "locked"})
  await settled()
  await settled()
  assert.equal(content().webContents.url, SCREEN_CHOOSER)
  assert.ok(await opens())
  await give(content())
  for (const [end, made] of Object.entries(CONFIRMATION_ENDS)) {
    const opened = confirmationOpened(content())
    locks = child.heard.filter((m) => m.type === "lock").length
    made(opened)
    await settled()
    assert.ok(opened.destroyed, end)
    assert.equal(child.heard.filter((m) => m.type === "lock").length, locks + 1, `a confirmation ${end} locks`)
    child.say({type: "locked"})
    await settled()
    await settled()
    assert.ok(await opens(), end)
    await give(content())
  }
})

// A departure on the box is confirmed as a lock is (internal/wayland):
// every window shown as cyfr is told to leave has closed, so the whole
// window closes before leave is sent, and the chooser connecting to the
// CYFR chosen comes up with the rail in a fresh one only once cyfr left
// and the pages parted.
test("on the screen a departure closes the app's window before cyfr is told to leave, and the chooser comes up in a fresh one with the rail", ON_LINUX, async () => {
  for (const [name, pressed, then] of [["a CYFR on the rail", () => select(PORT_B), "&connect=" + encodeURIComponent(PORT_B)],
    ["This box on the rail", () => press("http://127.0.0.1:7340/rail/box"), "&way=box"]]) {
    await screenStarted()
    assert.ok(await opens(), name)
    await give(content())
    const before = frame()
    let closedAtLeave = null
    const heard = child.heard
    const push = heard.push.bind(heard)
    heard.push = (m) => {
      if (m.type === "leave") closedAtLeave = before.isDestroyed()
      return push(m)
    }
    assert.ok(pressed().prevented, name)
    await turns()
    assert.equal(closedAtLeave, true, `${name}: the window was closed as leave was sent`)
    assert.deepEqual(world.endedSelf, [], `${name}: the close ends nothing`)
    assert.equal(content(), undefined, `${name}: nothing shows until cyfr left`)
    child.say({type: "left", id: leaves().at(-1).id})
    await turns()
    assert.notEqual(frame(), before, name)
    assert.equal(content().webContents.url, SCREEN_CHOOSER + then, name)
    assert.equal(rail()?.webContents.url, RAIL + AS_LIST, `${name}: the rail in the fresh window`)
  }
})

// A row's menu, and the dialog its Forget opens, are the window's: a lock
// or a departure closes them with it, and an answer given after that
// forgets nothing. On the box no window outlives a lock.
test("a lock closes a row's menu and its Forget's dialog, and an answer after it forgets nothing", async () => {
  for (const screen of [false, true]) {
    if (screen && process.platform !== "linux") continue
    if (screen) await screenStarted()
    else await started()
    let answered
    let aborted = null
    world.messageBox = (_parent, options) => new Promise((resolve) => {
      answered = resolve
      options.signal.addEventListener("abort", () => { aborted = true })
    })
    press(menuOf(PORT_B))
    const menu = world.popups.at(-1)
    choose(menu, FORGET)
    child.say({type: "locked"})
    await turns()
    assert.equal(aborted, true, `the dialog was closed (screen ${screen})`)
    assert.ok(menu.closed.length > 0, `the menu was closed (screen ${screen})`)
    answered({response: 0})
    await turns()
    assert.deepEqual(forgets(), [], `an answer after the lock forgets nothing (screen ${screen})`)
  }
})

test("on macOS and Windows the screen road is refused", {skip: process.platform === "linux" && "it runs there"}, async () => {
  const said = await screenStarted()
  assert.equal(world.exited, 2)
  assert.deepEqual(world.spawned, [])
  assert.ok(said.some((l) => l.startsWith("refused: --screen-project")))
  world.exited = undefined
})

// Its pages' destruction held past the departure's deadline, a teardown
// whose cyfr was ended goes on after the fresh cyfr opened the same CYFR
// again: it closes no connection, of the session left or the fresh run's.
test("a teardown begun under a cyfr that has ended closes no connection once the fresh cyfr opened that CYFR again", async () => {
  await signedIn()
  const old = child
  world.holdPages = true
  mock.timers.enable({apis: ["setTimeout"]})
  try {
    assert.ok(select(PORT_B).prevented)
    await turns()
    assert.ok(world.heldPages.length > 0)
    assert.deepEqual(world.connections, [])
    mock.timers.tick(DEPARTURE_MS)
    await turns()
    assert.equal(old.killed, "SIGKILL")
    old.emit("exit", null, "SIGKILL")
    await turns()
    world.holdPages = false
    child.say({type: "ready", url: READY, rail: RAIL, update: UPDATE})
    await turns()
    assert.ok(await opens())
    assert.equal(content().webContents.url, HOME + SIGNED)
    letPagesGo()
    await turns(6)
    assert.deepEqual(world.connections, [], "the old teardown closed connections under the fresh run")
  } finally {
    mock.timers.reset()
  }
})

// ---- a CYFR reached by its link ----

const LINKED = "http://h-xeypbemm44chehc5.localhost:4000"
const PROXY = "socks5://127.0.0.1:41234"
const ROUTE = {mode: "fixed_servers", proxyRules: PROXY, proxyBypassRules: "<-loopback>,127.0.0.1:7340"}
const proxiesOf = (partition) => world.proxies.filter((p) => p.partition === partition).map((p) => p.config)

test("the content's session takes a linked CYFR's route at its proposal, and its own setting back once that proposal opens nothing", async () => {
  await started()
  const chooser = content().webContents.session.partition
  child.proposes(LINKED, {proxy: PROXY})
  await turns()
  assert.deepEqual(proxiesOf(chooser), [ROUTE], "routed at the proposal")
  child.proposes(HOME)
  await turns()
  assert.deepEqual(proxiesOf(chooser), [ROUTE, {mode: "system"}], "a newer proposal with none gives the setting back")
})

test("a linked CYFR opens in the session that has its route, given before anything of it loads, and the chooser shown after it has none", async () => {
  await started()
  const store = content().webContents.session.partition
  child.proposes(LINKED, {proxy: PROXY})
  await turns()
  saysOpened(LINKED)
  await turns()
  assert.deepEqual(world.proxies, [{partition: store, config: ROUTE, loadsBefore: 0}])
  assert.deepEqual(world.loads.map((l) => l.url), [LINKED + SIGNED])
  assert.equal(content().webContents.session.partition, store)
  fails(content(), LINKED + "/threads")
  await turns()
  child.say({type: "left", id: 1})
  await turns()
  const shown = content().webContents.session.partition
  assert.ok(shown !== store && !shown.startsWith("persist:"), "the chooser in another session of memory's")
  assert.deepEqual(proxiesOf(shown), [], "the chooser's session after a failed load")
})

// Without the route the engine resolves the private address to this
// computer's own loopback, where any program may listen on that port, and
// the page's address carries the ticket that signs the app in.
test("a linked CYFR that opens before the engine took its route loads nothing until it has it", async () => {
  await started()
  let took
  world.proxying = () => new Promise((resolve) => { took = resolve })
  child.proposes(LINKED, {proxy: PROXY})
  await turns()
  saysOpened(LINKED)
  await turns()
  assert.deepEqual(world.loads, [], "nothing of it loads with no route")
  took()
  await turns()
  assert.deepEqual(world.loads.map((l) => l.url), [LINKED + SIGNED])
})

test("a linked CYFR whose route cannot be given loads nothing of it and is left, the chooser then saying why; on the screen a lock does it", async () => {
  for (const screen of [false, true]) {
    if (screen && process.platform !== "linux") continue
    if (screen) await screenStarted()
    else await started()
    world.proxying = () => Promise.reject(new Error("the proxy setting was refused"))
    child.proposes(LINKED, {proxy: PROXY})
    await turns()
    saysOpened(LINKED)
    await turns()
    assert.deepEqual(world.loads, [], `screen ${screen}: nothing of it loaded`)
    assert.deepEqual(answers().map((m) => m.type).filter((type) => ["lock", "leave"].includes(type)), [screen ? "lock" : "leave"], `screen ${screen}`)
    if (screen) await saysLocked({})
    else child.say({type: "left", id: 1})
    await turns()
    assert.equal(content().webContents.url, (screen ? SCREEN_CHOOSER : CHOOSER_AT + "on=app") + "&notice=" + encodeURIComponent("unrouted " + LINKED), `screen ${screen}: connecting to none by itself`)
  }
})
