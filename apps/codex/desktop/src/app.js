// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The CYFR app's main process: it starts cyfr desktop-serve (or, as the
// box's screen, cyfr internal screen-shell), owns every
// window the app has, and holds each to its rules (policy.js).
//
// What main does is decided in one place, states.js: every event, from
// cyfr, from a window or from the system, goes through its `step`, and
// this file carries out the effects it answers, in order, and nothing
// else. cyfr serves the sign-in, the chooser, the rail and the device's pages
// on loopback. main shows them in its one window: the rail, the list of
// CYFRs, in a view of its own at the window's left, once someone is signed
// in, and the content beside it,
// in a view that is replaced whenever what it shows changes owner, with a
// memory-only session new each time. The account is the app's: the sign-in
// signs it in once, the account service's passkey page shown in place of the
// content where a passkey does, and from then on cyfr opens each CYFR under
// this computer's key and answers the address main loads.

import {spawn} from "node:child_process"
import {randomBytes} from "node:crypto"
import {mkdirSync, readFileSync, renameSync, writeFileSync} from "node:fs"
import path from "node:path"

import {BaseWindow, BrowserWindow, Menu, WebContentsView, app, dialog, nativeTheme, safeStorage, session, shell} from "electron"

import {RUN_HEADER, lines, readFromCyfr, toCyfr} from "./process.js"
import {ACCOUNT_STORE, APP_AGENT, LOCALHOST_IS_IPV4, LOOPBACK, accountLoad, confirmationShown, documentHeaders, grants, linkRoute,
  oneStepPage, ordinaryConfirmation, parse, printed, screenProject, unlistedSwitch} from "./policy.js"
import {ABORTED, DEPARTURE_MS, atChooser, initial, routeOf, step} from "./states.js"

const READY_WITHIN_MS = 20_000
/** How long the passkey's page has to load before the person is told it did not. */
export const ACCOUNT_WITHIN_MS = 20_000
// How long the passkey's page may stay open, whatever it does: past it the
// opening ends as the person's leaving does, which Escape ends it at too.
export const ACCOUNT_BOUND_MS = 300_000

// Whether view `v` still holds its page: once destroyed, a view has no
// webContents.
const alive = (v) => !!v?.webContents && !v.webContents.isDestroyed()
/** How long a killed cyfr has to exit before a fresh one starts all the same. */
export const RESTART_WAIT_MS = 5_000
// How long the app's end waits for a clear or a flush under way.
const END_WAITS_MS = 5000
// The rail's width, as the list at the window's left, and its height, as the
// foot under the page.
const RAIL = 72
const FOOT = 48
// The update's card beside the rail: its width at most, and how far above the
// window's foot its own stands, so its pointer (update.css) meets the middle
// of the control, over the person's initial or on a box, which has none, at
// the rail's end, or of that initial (rail.css).
const CARD = 330
const CARD_FOOT = {control: 73, box: 21, person: 2}
// What the window shows where no page has painted yet: the app's pages'
// ground, the console's surface-base (internal/desktop/assets/tokens.css,
// which tokens.test.mjs holds this to).
// The ground a window shows before its page has drawn: the pages' own, in
// light and in dark (tokens.css --color-surface-base).
const GROUND = {light: "#f6f6f3", dark: "#1d1e1c"}
// Light or dark, as a page's theme-color says it: a light ground or a dark
// one; `system` for a page that declares none, or a colour that is none.
export function schemeOf(color) {
  const hex = /^#([0-9a-f]{6})/i.exec(color || "")?.[1]
  if (!hex) return "system"
  const [r, g, b] = [0, 2, 4].map((i) => parseInt(hex.slice(i, i + 2), 16))
  return 0.2126 * r + 0.7152 * g + 0.0722 * b > 127 ? "light" : "dark"
}
const ground = () => (nativeTheme.shouldUseDarkColors ? GROUND.dark : GROUND.light)
// The input events by which a person acts in a page (Electron's
// input-event types): a press, a touch or a key, never the page's own focus.
const PERSON_INPUT = new Set(["mouseDown", "touchStart", "gestureTapDown", "rawKeyDown", "keyDown"])
const SECURE = {
  sandbox: true,
  contextIsolation: true,
  nodeIntegration: false,
  nodeIntegrationInSubFrames: false,
  webSecurity: true,
  allowRunningInsecureContent: false,
  webviewTag: false,
  navigateOnDragDrop: false,
  spellcheck: false,
  safeDialogs: true,
  devTools: false
}

// All the app prints: no address with its fragment or query (printed).
const print = (line) => process.stderr.write(`${printed(line)}\n`)

// The two roads by which the engine prints an address whole, each closed
// before it has loaded one. It reports every failed load as a process
// warning, which Node's own printer writes as it is, whoever listens for
// the failure or handles the load's promise: that printer is replaced.
// And ELECTRON_ENABLE_LOGGING has it print each page's console with the
// page's address: the engine reads it again after main's first turn, so
// dropping it here drops it.
function ownOutput() {
  delete process.env.ELECTRON_ENABLE_LOGGING
  process.removeAllListeners("warning")
  process.on("warning", ({name, code, message, detail}) =>
    print(`CYFR: warning: ${code ? `[${code}] ` : ""}${name}: ${message}${detail ? `\n${detail}` : ""}`))
}

// Who began a navigation of `contents` (`asker`) and, where that was its
// top frame, the address of the document committed there (`by`): never one
// still loading, and never where a redirect goes.
function begun(event, contents) {
  const asker = askerOf(event, contents)
  return {asker, by: asker === "top" ? contents.mainFrame.url : ""}
}

// Who asked for a navigation of `contents`, as the engine reports its
// initiator: its top frame ("top"), a frame asking for itself or a frame
// inside it ("frame-inside"), a frame asking for any other
// ("frame-outside"), or none.
function askerOf(event, contents) {
  const i = event.initiator
  if (!i) return "none"
  const same = (a, b) => !!a && !!b && a.processId === b.processId && a.routingId === b.routingId
  if (same(i, contents.mainFrame)) return "top"
  for (let f = event.frame; f; f = f.parent) if (same(f, i)) return "frame-inside"
  return "frame-outside"
}

/**
 * Start the app around the cyfr at `cyfr` (an absolute path). `keyStore` is
 * whether this system's own key store keeps the app's key (wrappingKey), and
 * `say`
 * reports what happens, one line a step, for whoever started the app.
 */
export function startApp({cyfr, keyStore = process.platform === "darwin" || process.platform === "win32", say = (line) => print(`CYFR: ${line}`), endSelf = () => process.kill(process.pid, "SIGKILL")}) {
  ownOutput()
  // Every switch but the few the app takes (policy.js SWITCHES) is
  // refused: the engine would open a debugging port, lift the sandbox or
  // web security, or trust any certificate for one.
  const unlisted = unlistedSwitch(process.argv.slice(1), process.platform)
  if (unlisted !== null) {
    say(`refused: --${unlisted} is not taken`)
    app.exit(2)
    return
  }
  // cyfr update and cyfr uninstall start the installed app with --quit
  // (cmd/app_update.go askAppToQuit), which asks the app this account
  // runs to end, as closing its window does, and ends with 3; with none
  // running it takes that one's place and ends at once, with 0. It opens
  // no window and starts no cyfr, so it needs no display. The box's
  // screen does not end when asked: its service is stopped instead
  // (states.js, second-instance).
  if (app.commandLine.hasSwitch("quit")) {
    if (app.requestSingleInstanceLock({quit: true})) {
      say("no CYFR app runs for this account")
      app.exit(0)
    } else {
      say("the CYFR app that runs for this account was asked to quit")
      app.exit(3)
    }
    return
  }
  // The box's screen (cmd/screen_app.go): one frameless, maximized window
  // with no menu, shown by the screen shell cyfr runs in that project's
  // folder.
  const screen = screenProject(app.commandLine.hasSwitch("screen-project"), app.commandLine.getSwitchValue("screen-project"),
    process.platform)
  if (screen === null) {
    say("refused: --screen-project names no project: give its absolute path, on Linux")
    app.exit(2)
    return
  }
  app.enableSandbox()
  if (!app.requestSingleInstanceLock()) {
    say("another CYFR app runs for this account: it is shown instead")
    app.exit(0)
    return
  }

  app.commandLine.appendSwitch("host-resolver-rules", LOCALHOST_IS_IPV4)
  let state = initial(screen)
  let child = null
  let frame = null // the app's one window, holding the rail and the content
  let keyboardHeld = null // the part of frame that last held the keyboard, "rail" or "content" (keyboardBack)
  let rail = null // the rail's view
  let listed = false // whether the rail is the list (or the foot, in the app)
  let railURL = "" // its address, as the last ready gave it
  let menuOpen = null // the rail's menu shown, or its Forget's dialog: {menu, asked}
  let content = null // the content's view
  let contentSession = null
  let routed = Promise.resolve(true) // whether contentSession took the last route it was given
  const children = new Set() // the content's confirmation windows
  let confirmation = null // the one of them that shows, hidden ones not (showConfirmation)
  let accountView = null // the passkey's page, shown over the content
  let card = null // the update's card, a view beside the rail: {url, view, height, at}
  let generation = 0
  // Every page closed and not yet gone, and the sessions it used, which a
  // departure waits for (part).
  let closing = {pages: [], sessions: new Set()}
  // What is being forgotten, one after the other, which quitting
  // waits for, so long (ending).
  let forgetting = Promise.resolve()

  // ---- the one place: every event goes through step ----

  function on(event) {
    const next = step(state, event)
    state = next.state
    for (const effect of next.do) carry(effect)
    return next
  }

  function carry(effect) {
    if (effect.say) say(effect.say)
    if (effect.close) closeContent()
    if (effect.part) part(effect.part.id)
    if (effect.deadline) {
      const {id} = effect.deadline
      setTimeout(() => on({type: "late", id}), DEPARTURE_MS).unref?.()
    }
    if (effect.restart) restartCyfr()
    if (effect.send) send(effect.send.type, effect.send.fields)
    if (effect.forget) {
      // A session in memory is never used again, cleared or not.
      const ses = contentSession
      const done = forgetting.then(() => Promise.resolve(ses?.clearStorageData()).then(() => {}, () => {}))
      forgetting = done
      done.then(() => on({type: "forgot"}))
    }
    if (effect.rail) openRail(effect.rail.url)
    if (effect.account) openAccount(effect.account.url)
    if (effect.unaccount) closeAccount()
    if (effect.update) openCard(effect.update.url)
    if (effect.sized) sizeCard(effect.sized)
    if (effect.unupdate) closeCard()
    if (effect.menu) rowMenu(effect.menu)
    if (effect["account-menu"]) {
      railMenu([{label: effect["account-menu"].name, enabled: false}, {type: "separator"},
        {label: "Check for updates", click: () => on({type: "check-chosen"})}, {label: "Sign out", click: () => on({type: "sign-out-chosen"})}])
    }
    if (effect.listed !== undefined) {
      listed = effect.listed
      layout()
    }
    if (effect.rename && rail) {
      // A change of its fragment alone, which the rail's page hears.
      give(rail)
      rail.webContents.loadURL(`${LOOPBACK}/rail/#rename=${encodeURIComponent(effect.rename.home)}`).catch(() => {})
    }
    if (effect.route && contentSession) {
      const ses = contentSession, {proxy} = effect.route
      routed = ses.setProxy(proxy ? linkRoute(proxy) : {mode: "system"}).then(() => true, () => {
        if (proxy && contentSession === ses) on({type: "unrouted"})
        return false
      })
    }
    if (effect.signin) {
      if (effect.signin === "again" && alive(content)) {
        // The sign-in shown again where it stands, with what its page holds.
        give(content)
        content.webContents.loadURL(`${LOOPBACK}/`).catch(() => {})
      } else openContent(`${LOOPBACK}/`, freshSession())
    }
    if (effect.page && content) {
      // A linked CYFR's page loads only once its session has its route:
      // with none the engine takes its private name to this computer's own
      // loopback, and the address, which signs its page in, with it.
      const v = content, {url} = effect.page
      routed.then((ok) => {
        if (ok && content === v) v.webContents.loadURL(url).catch(() => {})
      })
    }
    if (effect.chooser) openContent(chooserAddress(effect.chooser, effect), freshSession())
    if (effect.back) back(chooserAddress(effect.back, effect))
    if (effect.end) {
      say(`cyfr ended: ${effect.end}`)
      if (child && child.exitCode === null) child.kill()
      closeFrame()
      message(`CYFR stopped: ${effect.end}. Quit the app and open it again.`)
    }
    if (effect.quit && screen) {
      // The one end of the screen's app, which every road that ends it
      // reaches (states.js: stopped, quit). On the box's screen the app
      // does not quit, it ends, and in this
      // turn: its end is what lets its launcher start it again, locked,
      // and the toolkit's teardown of the window just closed runs in the
      // loop's next turns, where it can hang the main thread (Gtk loading
      // an icon through glycin) before anything of main's runs again, an
      // exit of the engine's included. So once cyfr is told, the process
      // ends itself by the kernel. Nothing of a session is on
      // disk, and cyfr ends with its pipe.
      if (child && child.exitCode === null) {
        send("shutdown")
        child.stdin.end()
      }
      quitting = true
      say("ended: the app's process ends itself, without the toolkit's teardown")
      endSelf()
    } else if (effect.quit) {
      ending(() => {
        if (child && child.exitCode === null) {
          send("shutdown")
          child.stdin.end()
        }
        quitting = true
        app.quit()
      })
    }
    if (effect.reload && content) content.webContents.reload()
    if (effect.external) shell.openExternal(effect.external.url).catch(() => say("the person's browser did not open"))
    if (effect.show && frame && !frame.isDestroyed()) {
      if (frame.isMinimized()) frame.restore()
      give(frame)
    }
  }

  // A row's menu on the rail, drawn by main: Rename, and Forget, confirmed by
  // the person in a dialog that names the CYFR as its row does, its address
  // and what it loses.
  // The context key or a long press opens it as a right-click does.
  // Each closes with the window (closeContent), a lock's or a departure's,
  // as cancelled: no answer of a menu shown before reaches the state after.
  function rowMenu({home, name}) {
    const confirm = (shown) => {
      dialog.showMessageBox(frame, {
        type: "warning", title: "CYFR", message: `Forget ${name} on this computer?`,
        detail: `The CYFR at ${home} leaves this app's list, with its link, its name and this computer's admission there. Your account, the CYFR itself ` +
          "and this computer's key stay as they are.",
        buttons: ["Forget", "Cancel"], cancelId: 1, defaultId: 1, noLink: true, signal: shown.asked.signal
      }).then(({response}) => {
        const mine = menuOpen === shown && !shown.asked.signal.aborted
        if (mine) menuOpen = null
        if (mine && response === 0) on({type: "forget-confirmed", home})
      }, () => {
        if (menuOpen === shown) menuOpen = null
      })
    }
    railMenu([{label: "Rename", click: () => on({type: "rename-chosen", home})},
      {label: "Forget this CYFR on this computer", click: confirm}])
  }
  // A menu of the rail's, each item's click given the menu it was shown in
  // while it still stands.
  function railMenu(items) {
    if (!frame || frame.isDestroyed()) return
    unmenu()
    const shown = {asked: new AbortController(), menu: null, frame}
    menuOpen = shown
    shown.menu = Menu.buildFromTemplate(items.map(({label, click, type, enabled = true}) => type ? {type} : ({label, enabled, click: () => {
      if (menuOpen === shown && click) click(shown)
    }})))
    shown.menu.popup({window: frame})
  }
  function unmenu() {
    const shown = menuOpen
    menuOpen = null
    if (!shown) return
    shown.asked.abort()
    if (shown.frame && !shown.frame.isDestroyed()) shown.menu?.closePopup(shown.frame)
  }

  // The app's one way out, `end`. It waits END_WAITS_MS at the most for
  // what is being forgotten, and never runs in the turn that
  // asked for it: where the system began the quit (SIGTERM, Cmd+Q, a
  // logout) the engine runs the microtasks before its before-quit returns,
  // and a quit made there re-enters the one under way, which then never
  // ends.
  function ending(end) {
    let timer
    const bound = new Promise((resolve) => { timer = setTimeout(resolve, END_WAITS_MS) })
    const go = () => {
      clearTimeout(timer)
      setImmediate(end)
    }
    Promise.race([forgetting, bound]).then(go, go)
  }

  // The chooser's address, as main alone loads it (no page reaches it,
  // policy.js chooserPath): cyfr's own, with whether it is the app's or a
  // box's screen's, which is main's alone to say,
  // what main has to tell, and where it goes on: connecting to a CYFR the
  // rail selected, or setting up. The run token in ready's
  // address is main's to keep (runToken), and none of the chooser's.
  const chooserAddress = (notices, {connect = "", way = ""} = {}) =>
    `${LOOPBACK}/bootstrap/#on=${screen ? "box" : "app"}` +
      (notices.length ? `&notice=${encodeURIComponent(notices.join(","))}` : "") +
      (connect ? `&connect=${encodeURIComponent(connect)}` : "") + (way ? `&way=${way}` : "")
  const runToken = () => new URLSearchParams(state.readyURL.split("#")[1] ?? "").get("token") ?? ""

  // ---- the window owner: every window and view the app has is made here ----

  function guard(ses, kind) {
    ses.webRequest.onHeadersReceived((details, callback) => {
      const page = details.webContents
      callback({responseHeaders: documentHeaders(kind, details.resourceType, details.responseHeaders ?? {},
        {pageGone: !page || page.isDestroyed()})})
    })
    ses.setPermissionRequestHandler((wc, permission, callback, details) => callback(grants(permission, permissionAsker(wc, details, details?.mediaTypes))))
    ses.setPermissionCheckHandler((wc, permission, _origin, details) => grants(permission, permissionAsker(wc, details, [details?.mediaType])))
    ses.setDevicePermissionHandler(() => false)
    ses.setDisplayMediaRequestHandler((_request, callback) => callback({}))
  }

  // The passkey page's store, given its rules before anything loads in it,
  // once. Its user agent names the app, and no other's does.
  let accountStore = null
  function accountSession() {
    if (!accountStore) {
      accountStore = session.fromPartition(ACCOUNT_STORE)
      guard(accountStore, "account")
      accountStore.setUserAgent(`${accountStore.getUserAgent()} ${APP_AGENT}`)
      accountStore.on("select-webauthn-account", chooseAccount)
    }
    return accountStore
  }

  // A content session of memory alone, new for each content opened, so a
  // CYFR's pages never meet what an opening before left.
  function freshSession() {
    const ses = session.fromPartition(`cyfr-${process.pid}-${++generation}`)
    guard(ses, "content")
    runHeader(ses)
    return ses
  }

  // The run token goes, as RUN_HEADER, on a request of ses only when it is
  // a POST to the chooser's addresses made by the chooser's own top
  // document in the content's view, and is no redirect's: a frame's,
  // another view's or window's, one to another address and a redirect's
  // target go without it, and one a page named itself loses it.
  function runHeader(ses) {
    const redirected = new Set()
    ses.webRequest.onBeforeRedirect((details) => redirected.add(details.id))
    ses.webRequest.onBeforeSendHeaders((details, callback) => {
      const headers = Object.fromEntries(Object.entries(details.requestHeaders ?? {})
        .filter(([name]) => name.toLowerCase() !== RUN_HEADER.toLowerCase()))
      if (!redirected.has(details.id) && chooserRequest(details)) headers[RUN_HEADER] = runToken()
      callback({requestHeaders: headers})
    })
  }
  function chooserRequest({method, url, webContents, frame}) {
    const top = webContents?.mainFrame
    const at = (address, path) => {
      try {
        const u = new URL(address)
        return u.origin === LOOPBACK && path(u.pathname)
      } catch {
        return false
      }
    }
    return method === "POST" && !!content && webContents === content.webContents && !!frame && !!top &&
      frame.processId === top.processId && frame.routingId === top.routingId && choosers.has(webContents) &&
      at(url, (p) => p.startsWith("/bootstrap/"))
  }
  // The content's views whose document is the chooser's (openContent).
  const choosers = new WeakSet()
  // A permission's asker as policy.js grants reads it: whether the asking
  // document is the chooser's, its frame the top one, and what it asks.
  const permissionAsker = (wc, details, media) => ({chooser: !!wc && choosers.has(wc), top: details?.isMainFrame === true,
    url: details?.requestingUrl ?? "", media: media ?? []})

  // The app's one window: the rail at its left and the content beside it,
  // both laid out again as it is resized, the on-screen keyboard's too.
  // On the box's screen every lock and every departure closes it
  // (closeContent), and the next comes up with the rail loaded again.
  function ensureFrame() {
    if (frame && !frame.isDestroyed()) return frame
    const f = new BaseWindow({width: 1280, height: 860, minWidth: 360, minHeight: 480, show: false, title: "CYFR", autoHideMenuBar: true,
      backgroundColor: ground(), ...(screen ? {frame: false} : {})})
    frame = f
    keyboardHeld = null
    f.on("focus", keyboardBack)
    f.on("resize", layout)
    f.on("closed", () => {
      if (frame === f) frame = null
      if (!retired.has(f)) on({type: "quit"})
    })
    if (screen) f.maximize()
    f.show()
    if (railURL) openRail(railURL)
    if (card) openCard(card.url)
    return f
  }
  // The frames main closed itself, whose close is no quit.
  const retired = new WeakSet()
  function closeFrame() {
    unmenu()
    const f = frame
    frame = null
    dropCard()
    if (rail && !rail.webContents.isDestroyed()) rail.webContents.close()
    rail = null
    if (f && !f.isDestroyed()) {
      retired.add(f)
      f.destroy()
    }
  }

  // As the app's window gains focus it gives the keyboard back to the part
  // that last held it, and to the content's page where none has, as in a
  // fresh window: a BaseWindow gives none of its views the keyboard, where
  // a BrowserWindow gives its own page. Without it a page whose document
  // committed before the compositor activated its window, as the chooser's
  // move on to the device's lock page does in the fresh window every lock
  // on the box's screen opens, took no key typed to it until a press
  // inside it. A person on a row of the rail keeps their place there: the
  // rail is the part that last held the keyboard only when they pressed or
  // typed in it (openRail).
  function keyboardBack() {
    if (keyboardHeld === "card" && card?.view) give(card.view)
    else if (keyboardHeld === "rail" && rail) give(rail)
    else keyboardToContent()
  }
  // The page the person sees: the passkey's page while it shows over the
  // sign-in, never the sign-in under it.
  const keyboardToContent = () => give(accountView ?? content)

  // The one way the app gives the keyboard to anything, `to` what it is
  // asked for, a view of its window or a window. What stands over that holds
  // it first: a confirmation's window, then `to`. A page given the keyboard
  // behind one brings the app's window forward again, which takes the
  // keyboard from it, and where no window manager keeps it on top covers it
  // too.
  function give(to) {
    const stands = (w) => w && !w.isDestroyed() ? w : null
    const holder = stands(confirmation) ?? to
    if (holder instanceof WebContentsView) {
      if (alive(holder)) holder.webContents.focus()
    } else stands(holder)?.focus()
  }
  // A confirmation's window shown, with the keyboard.
  function showConfirmation(w) {
    confirmation = w
    w.show()
    give(w)
  }

  // Where the rail is: the list at the window's left, on the box's screen
  // and in the app while it holds a CYFR, or else the foot under the page.
  // Its page is told which in its address's fragment (rail.js), never
  // guessing it from its shape: with each load main gives it (openRail), and
  // as it changes (layout).
  const asList = () => !!screen || listed
  const drawnAs = () => (asList() ? "list" : "foot")
  let railAs = null // what the rail's page was told it is
  // Whether the page beside the rail shows light or dark, where it says:
  // a CYFR's page declares the ground of the mode it shows (its
  // theme-color), its person's own choice or the system's, and the rail is
  // told it in its address's fragment, as it is told what it is drawn as.
  // With no page that says, the rail is as the system is.
  let railScheme = "system"
  const railAddress = (url) => `${url}&as=${railAs}&scheme=${railScheme}`
  function contentScheme(v, color) {
    if (content !== v) return
    const scheme = schemeOf(color)
    if (scheme === railScheme) return
    railScheme = scheme
    if (rail && railURL && !rail.webContents.isDestroyed()) rail.webContents.loadURL(railAddress(railURL)).catch(() => {})
    tellCard()
  }
  // Where the content is: the window's content area beside the list, or
  // above the foot.
  function contentRect() {
    const {width, height} = frame.getContentBounds()
    if (rail && !asList()) return {x: 0, y: 0, width, height: Math.max(0, height - FOOT)}
    const left = rail ? RAIL : 0
    return {x: left, y: 0, width: Math.max(0, width - left), height}
  }
  function layout() {
    if (!frame || frame.isDestroyed()) return
    const {width, height} = frame.getContentBounds()
    if (rail) rail.setBounds(asList() ? {x: 0, y: 0, width: RAIL, height} : {x: 0, y: Math.max(0, height - FOOT), width, height: FOOT})
    if (rail && railAs !== drawnAs()) {
      railAs = drawnAs()
      // Its own address, read token and all: a change that comes before
      // the page's first load committed replaces that load, and must give
      // the page what that load would have.
      rail.webContents.loadURL(railAddress(railURL)).catch(() => {})
      tellCard()
    }
    if (content) content.setBounds(contentRect())
    if (accountView) accountView.setBounds(contentRect())
    layCard()
  }
  // A window over the content: centred in its rectangle, on the screen.
  function overContent(width, height) {
    if (!frame || frame.isDestroyed()) return {width, height}
    const at = frame.getContentBounds()
    const r = contentRect()
    const w = Math.min(width, r.width), h = Math.min(height, r.height)
    return {width: w, height: h, x: Math.round(at.x + r.x + (r.width - w) / 2), y: Math.round(at.y + r.y + (r.height - h) / 2)}
  }

  // Every view and window the app makes has two ends for its page, which
  // endsOf names (ends): `failed`, a load of its top frame that failed,
  // with the engine's code and the address, and `lost`, its page's process
  // gone. A confirmation window the engine made for a page gets the same
  // two (confirmationEnds). A window shows as it is made, its ground first:
  // the engine's word that a page is ready to show (ready-to-show) does not
  // always come on a Wayland desktop. It is given the keyboard once its page
  // is there, which the app's window may have taken since.
  function window(ses, options, endsOf) {
    const w = new BrowserWindow({
      width: 1280, height: 860, title: "CYFR", autoHideMenuBar: true, backgroundColor: ground(), ...(screen ? {frame: false} : {}), ...options,
      webPreferences: {...SECURE, session: ses}
    })
    w.webContents.on("will-attach-webview", (event) => event.preventDefault())
    w.webContents.once("did-finish-load", () => {
      give(w)
    })
    ends(w.webContents, endsOf(w))
    return w
  }

  // The engine takes no load from inside its report of a loss, nor a
  // window's close from inside its report of a failed load (closingLoad).
  function ends(contents, {failed, lost}) {
    contents.on("did-fail-load", (_event, code, _why, url, isMainFrame) => {
      if (isMainFrame) failed(code, url)
    })
    contents.on("render-process-gone", () => setImmediate(lost))
  }
  function closingLoad(end) {
    return (code) => {
      if (code !== ABORTED) setImmediate(end)
    }
  }

  // A confirmation window's two ends are one: its page failed (a refused
  // or replaced load, ABORTED, is none) or lost, it is closed, and main
  // hears it: on the screen that locks; on a desktop the person is back on
  // the CYFR's page.
  function confirmationEnds(w) {
    const end = () => {
      if (w.isDestroyed()) return
      w.destroy()
      on({type: "lost", window: "child"})
    }
    return {failed: closingLoad(end), lost: end}
  }

  // A one step's window, hidden while its page is the one step's: its
  // page failed or lost, it loads the ordinary page for the same record,
  // shown, once; after that its two ends are any confirmation window's.
  function oneStepEnds(w, address) {
    const ordinary = confirmationEnds(w)
    let fallen = false
    const fall = (then) => () => {
      if (w.isDestroyed()) return
      const shown = ordinaryConfirmation(address)
      if (fallen || !shown) return then()
      fallen = true
      w.loadURL(shown).catch(() => {})
      showConfirmation(w)
    }
    return {
      failed: (code, url) => (fallen ? ordinary.failed(code, url) : closingLoad(fall(() => ordinary.lost()))(code)),
      lost: () => (fallen ? ordinary.lost() : setImmediate(fall(() => ordinary.lost())))
    }
  }

  // A view or window of the content's own (`which`: the content or a
  // confirmation window) asks step about each of its loads; so does the
  // rail's ("rail"). A confirmation window's first load is of the address
  // the window handler opened it for (`first`), which that handler
  // decided: the engine names some frame of the opener as its initiator,
  // not reliably the top one.
  function confine(contents, which, first = null) {
    const ask = (event, redirect = false) => {
      const opening = first !== null && event.isMainFrame && event.url === first
      if (event.isMainFrame) first = null
      const {asker, by} = begun(event, contents)
      const decided = on({type: "navigate", window: which, url: event.url, target: event.isMainFrame ? "top" : "frame",
        asker: opening ? "top" : asker, by, showing: contents.getURL(), redirect})
      if (!decided.allow) event.preventDefault()
    }
    contents.on("will-navigate", (event) => ask(event))
    contents.on("will-redirect", (event) => ask(event, true))
    contents.on("will-frame-navigate", (event) => {
      if (!event.isMainFrame) ask(event)
    })
    contents.on("will-attach-webview", (event) => event.preventDefault())
    contents.setWindowOpenHandler(() => ({action: "deny"}))
  }

  // The app's own memory session, which holds nothing but its own pages:
  // the rail and the update's card.
  let appStore = null
  function appSession() {
    if (!appStore) {
      appStore = session.fromPartition(`cyfr-app-${process.pid}`)
      guard(appStore, "content")
    }
    return appStore
  }

  // F6 moves the keyboard from `contents` to the other part of the window,
  // the rail or the page on top (`to`), as a browser's F6 moves it between
  // its parts: what the rail offers, an update and Sign out among it, is
  // reached by keys as by the pointer.
  function partKey(contents, to) {
    contents.on("before-input-event", (event, input) => {
      if (input.type !== "keyDown" || input.key !== "F6" || input.control || input.alt || input.meta) return
      event.preventDefault()
      to()
    })
  }

  // The rail's view, in the app's own session: loaded again at each
  // ready, whose read token is new.
  function openRail(url) {
    railURL = url
    // A window made now loads it itself (ensureFrame).
    if (!frame || frame.isDestroyed()) return void ensureFrame()
    railAs = drawnAs()
    if (!rail) {
      rail = new WebContentsView({webPreferences: {...SECURE, session: appSession()}})
      confine(rail.webContents, "rail")
      // The rail holds the keyboard only by a person's press or key in it;
      // one it takes by itself, its page loading after the content's, is
      // given back to the content. Its focus is told before the press that
      // gave it, so it is read once that press has been told.
      const r = rail
      r.webContents.on("input-event", (_event, input) => {
        if (rail === r && PERSON_INPUT.has(input.type)) keyboardHeld = "rail"
      })
      r.webContents.on("focus", () => setTimeout(() => {
        if (rail === r && keyboardHeld !== "rail") keyboardToContent()
      }, 0))
      partKey(r.webContents, () => {
        keyboardHeld = "content"
        keyboardToContent()
      })
      // A lost rail is shown again at its address, told what it is drawn
      // as; one that failed to load is tried again at the next ready.
      ends(rail.webContents, {failed: () => {}, lost: () => { if (rail === r) openRail(railURL) }})
      frame.contentView.addChildView(rail)
      layout()
    }
    rail.webContents.loadURL(railAddress(url)).catch(() => {})
  }

  // The update's card at `url`, in the app's own session, whose every
  // navigation is an act or nothing (states.js, window "update"): a view over
  // the content, told what the rail is told, and laid out once its page says
  // how high it is (sizeCard). A page that failed to load or was lost is
  // loaded again. A window made meanwhile loads it itself (ensureFrame).
  function openCard(url) {
    dropCard()
    card = {url, view: null, height: 0, at: "control"}
    if (!frame || frame.isDestroyed()) return
    const v = new WebContentsView({webPreferences: {...SECURE, session: appSession()}})
    card.view = v
    // The page draws its own shape, its shadow over what lies under it.
    v.setBackgroundColor("#00000000")
    const contents = v.webContents
    confine(contents, "update")
    contents.on("focus", () => {
      if (card?.view === v) keyboardHeld = "card"
    })
    partKey(contents, () => {
      if (rail && !rail.webContents.isDestroyed()) {
        keyboardHeld = "rail"
        give(rail)
      }
    })
    const again = () => { if (card?.view === v) openCard(url) }
    ends(contents, {failed: closingLoad(() => setTimeout(again, 2000)), lost: again})
    frame.contentView.addChildView(v)
    layCard()
    contents.loadURL(railAddress(url)).catch(() => {})
  }
  // The card stands over whatever the window shows, added or not since.
  function layCard() {
    if (!card?.view || !frame || frame.isDestroyed()) return
    const {width, height} = frame.getContentBounds()
    const left = asList() ? RAIL : 0
    const w = Math.min(CARD, width - left)
    const foot = asList() ? CARD_FOOT[card.at === "control" && screen ? "box" : card.at] : FOOT
    const h = Math.min(card.height, height - foot)
    card.view.setBounds({x: asList() ? left : Math.round((width - w) / 2), y: height - foot - h, width: w, height: h})
    frame.contentView.addChildView(card.view)
  }
  // One that was asked for takes the keyboard, once, while the rail its press
  // was on still holds it.
  function sizeCard({height, at, keys}) {
    if (!card?.view) return
    const first = !card.height
    Object.assign(card, {height, at})
    layCard()
    if (first && keys && keyboardHeld === "rail") give(card.view)
  }
  function tellCard() {
    if (alive(card?.view)) card.view.webContents.loadURL(railAddress(card.url)).catch(() => {})
  }
  function closeCard() {
    const held = keyboardHeld === "card"
    dropCard()
    card = null
    if (!held) return
    keyboardHeld = "rail"
    keyboardBack()
  }
  // Its view taken from the window and destroyed.
  function dropCard() {
    const v = card?.view
    if (!v) return
    card.view = null
    if (frame && !frame.isDestroyed()) frame.contentView.removeChildView(v)
    if (alive(v)) v.webContents.close()
  }

  // The content's view, at `address` in session `ses`: what showed before
  // is closed already (close), or is closed now.
  function openContent(address, ses) {
    ensureFrame()
    if (content) dropContent()
    contentSession = ses
    routed = Promise.resolve(true)
    const v = new WebContentsView({webPreferences: {...SECURE, session: ses}})
    const heard = (event) => {
      if (content === v) on(event)
    }
    content = v
    const contents = v.webContents
    contents.on("did-change-theme-color", (_event, color) => contentScheme(v, color))
    contents.on("focus", () => {
      if (content === v) keyboardHeld = "content"
    })
    partKey(contents, () => {
      if (content !== v || !rail || rail.webContents.isDestroyed()) return
      keyboardHeld = "rail"
      give(rail)
    })
    ends(contents, {failed: (code, url) => heard({type: "load-failed", code, url}), lost: () => heard({type: "lost"})})
    confine(contents, "content")
    // The window handler opens only the device's two loopback confirmation
    // routes, and asks for a web link of the CYFR
    // open's page in the person's browser (step's open-window), as the
    // document committed in the top frame (`by`). Electron does not say
    // which frame asked; Prism's own frame rules refuse every frame it
    // serves a window and the top frame (Compendium.Tincture.Rules), and
    // the asker check refuses a frame's navigation of the top frame.
    // The device asks one confirmation at a time, so its window is one: a
    // second press, of the same change or another, is shown in it, read
    // again, and opens no other.
    let opening = null, asking = null
    contents.setWindowOpenHandler(({url}) => {
      if (on({type: "open-window", url, by: contents.mainFrame.url}).open !== "child") return {action: "deny"}
      if (asking) {
        asking.webContents.loadURL(url).catch(() => {})
        if (asking.isMinimized()) asking.restore()
        showConfirmation(asking)
        return {action: "deny"}
      }
      opening = url
      return {action: "allow", overrideBrowserWindowOptions: {
        ...overContent(520, 640), parent: frame, autoHideMenuBar: true, show: confirmationShown(url),
        webPreferences: {...SECURE, session: ses}
      }}
    })
    contents.on("did-create-window", (opened) => {
      const first = opening
      opening = null
      children.add(opened)
      asking = opened
      // A one step's window stays hidden while its page is the one step's:
      // the system's prompt is what the person sees, and the page closes
      // the window once confirmed. Any other page it comes to is shown.
      const oneStep = !confirmationShown(first)
      if (oneStep) {
        opened.webContents.on("did-finish-load", () => {
          if (!opened.isDestroyed() && !oneStepPage(opened.webContents.getTitle())) {
            showConfirmation(opened)
          }
        })
      } else confirmation = opened
      opened.on("closed", () => {
        if (confirmation === opened) confirmation = null
        children.delete(opened)
        if (asking === opened) asking = null
      })
      ends(opened.webContents, oneStep ? oneStepEnds(opened, first) : confirmationEnds(opened))
      confine(opened.webContents, "child", first)
    })
    // The chooser's document is the one a commit at the chooser's address
    // made, which only main's own load of it can begin (policy.js
    // chooserPath); a change of address within a document makes no
    // document the chooser's, and another document's commit ends it. In the
    // app the CYFR's page takes its place, and its history goes with it: a
    // step back would show a chooser whose CYFR is open already.
    contents.on("did-navigate", (_event, url) => {
      if (atChooser(url)) choosers.add(contents)
      else if (choosers.delete(contents) && !screen) contents.navigationHistory.clear()
    })
    frame.contentView.addChildView(v)
    layout()
    // A session the CYFR main keeps to by its link opens in is given its
    // route before anything loads in it (states.js routeOf); one that cannot
    // be given loads nothing.
    const proxy = routeOf(state)
    if (!proxy) return void contents.loadURL(address).catch(() => {})
    ses.setProxy(linkRoute(proxy)).then(() => {
      if (content === v) contents.loadURL(address).catch(() => {})
    }, () => heard({type: "unrouted"}))
  }

  // The chooser shown in place of a CYFR's page that did not load, on the
  // box's screen, as a document of main's own load in the content's view as
  // it stands, whose tab holds the device's
  // unlocking (its page's sessionStorage). Each step only while that
  // content still stands: a lock or a departure in between closed it.
  function back(address) {
    const v = content
    const standing = (then) => () => {
      if (v && content === v) then()
    }
    setImmediate(standing(() => {
      // Into a chooser already showing, a load that changes only its
      // fragment makes no new document, and the page would not read
      // main's words: that load is then reloaded, which makes one.
      const inPage = atChooser(v.webContents.getURL())
      v.webContents.loadURL(address).then(standing(() => {
        if (inPage) v.webContents.reload()
      })).catch(() => {})
    }))
  }

  // The passkey's page at `address`, in the app's window in place of what the
  // content shows: the account service's page that signs the app in
  // (states.js opening), in a view and a store of its own, from which no page
  // of the app's is reachable. It is given the keyboard, since the page asks
  // for the passkey as it opens and the engine asks only for a page that holds
  // it. A page of it that failed, was lost or did not load in
  // ACCOUNT_WITHIN_MS ends the opening; main's own close tells nothing.
  //
  // The sign-in it was opened from stays under it, as it stands, with what its
  // page holds, the proof its forms carry among it: once the opening ends it
  // shows again, and loads again once cyfr says its page has something to say
  // (states.js not-signed-in). The person can always leave the page, by
  // Escape or as ACCOUNT_BOUND_MS runs out, each main's own, whatever the
  // page does or does not draw.
  function openAccount(address) {
    ensureFrame()
    closeAccount()
    const v = new WebContentsView({webPreferences: {...SECURE, session: accountSession()}})
    accountView = v
    const contents = v.webContents
    const heard = (event) => accountView === v ? on(event) : {allow: false}
    const failed = () => heard({type: "account-failed"})
    // From the view's making, and from each load in it.
    let late = setTimeout(failed, ACCOUNT_WITHIN_MS)
    const waits = (again) => {
      clearTimeout(late)
      if (again) late = setTimeout(failed, ACCOUNT_WITHIN_MS)
    }
    // Every navigation of the top frame, however it began (the page's own,
    // main's load or reload, a history move, a change of fragment), starts
    // here: the one reader decides it, and a refused one ends the opening.
    contents.on("did-start-navigation", (details) => {
      if (details.isMainFrame && !details.isSameDocument) waits(true)
      if (details.isMainFrame) heard({type: "account-started", url: details.url})
    })
    contents.on("did-finish-load", () => {
      waits(false)
      if (accountView === v) give(v)
    })
    const bound = setTimeout(() => heard({type: "account-left"}), ACCOUNT_BOUND_MS)
    bound.unref?.()
    contents.once("destroyed", () => {
      waits(false)
      clearTimeout(bound)
    })
    contents.on("before-input-event", (event, input) => {
      if (input.type !== "keyDown" || input.key !== "Escape") return
      event.preventDefault()
      heard({type: "account-left"})
    })
    partKey(contents, () => {
      if (accountView !== v || !rail || rail.webContents.isDestroyed()) return
      keyboardHeld = "rail"
      give(rail)
    })
    ends(contents, {failed: closingLoad(failed), lost: failed})
    // What that event cannot do: cancel a navigation before its request is
    // sent. The engine raises these for the page's own navigations, a
    // redirect and a frame's alone.
    const ask = (event) => {
      if (!heard({type: "account-navigate", url: event.url, target: event.isMainFrame ? "top" : "frame"}).allow) event.preventDefault()
    }
    contents.on("will-navigate", ask)
    contents.on("will-redirect", ask)
    contents.on("will-frame-navigate", (event) => {
      if (!event.isMainFrame) ask(event)
    })
    // The page ends by changing its own address, which loads nothing.
    contents.on("did-navigate-in-page", (_event, url, isMainFrame) => {
      if (isMainFrame) heard({type: "account-landed", url})
    })
    contents.on("will-attach-webview", (event) => event.preventDefault())
    contents.setWindowOpenHandler(() => ({action: "deny"}))
    frame.contentView.addChildView(v)
    layout()
    give(v)
    contents.loadURL(address).catch(() => {})
  }

  function closeAccount() {
    const v = accountView
    accountView = null
    if (!v) return
    if (frame && !frame.isDestroyed()) frame.contentView.removeChildView(v)
    if (alive(v)) v.webContents.close()
    // The page it stood over has the keyboard again.
    keyboardToContent()
  }

  function message(text) {
    const ses = session.fromPartition(`cyfr-message-${process.pid}`)
    guard(ses, "content")
    // Its page failed or lost, the app ends as at the window's close.
    const quit = () => on({type: "quit"})
    const w = window(ses, {width: 560, height: 320}, () => ({failed: closingLoad(quit), lost: quit}))
    const block = (event) => event.preventDefault()
    w.webContents.on("will-navigate", block)
    w.webContents.on("will-redirect", block)
    w.webContents.setWindowOpenHandler(() => ({action: "deny"}))
    w.on("closed", () => on({type: "quit"}))
    w.loadURL(sentence(text))
  }

  // Main's own page, saying `text` alone: no script, nothing it can load.
  function sentence(text) {
    const page = "<!doctype html><meta charset=utf-8><meta http-equiv=Content-Security-Policy content=\"default-src 'none'; style-src 'unsafe-inline'\">" +
      "<title>CYFR</title><style>:root{color-scheme:light dark}body{font:1.1rem system-ui,sans-serif;margin:2rem}</style>" +
      `<h1>CYFR</h1><p>${text.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`)}</p>`
    return "data:text/html;charset=utf-8," + encodeURIComponent(page)
  }

  // A page closed, and the session it used, for the next departure to
  // wait on.
  function closed(contents) {
    if (!contents || contents.isDestroyed()) return
    closing.sessions.add(contents.session)
    closing.pages.push(new Promise((resolve) => contents.once("destroyed", resolve)))
  }

  // The content's view taken from the window and destroyed.
  function dropContent() {
    const v = content
    if (v) contentScheme(v, null)
    content = null
    if (!v) return
    closed(v.webContents)
    frame?.contentView.removeChildView(v)
    if (!v.webContents.isDestroyed()) v.webContents.close()
  }

  // Close the content at once: every content
  // view and confirmation window destroyed, whatever a page does.
  function closeContent() {
    const windows = [...children].filter((w) => !w.isDestroyed())
    children.clear()
    for (const w of windows) {
      closed(w.webContents)
      w.destroy()
    }
    dropContent()
    unmenu()
    // On the box's screen a lock is confirmed by the compositor's list of
    // windows: every window shown at the lock closed (internal/wayland).
    // So the content's close closes the app's window too, and what shows
    // next, the locked screen's page among them, comes up in a fresh one.
    if (screen) closeFrame()
  }

  // A departure's teardown: every page closed has gone, and the
  // connections of the sessions they used, live sockets among them, are
  // closed; then parted, with the departure's id. A teardown whose cyfr has
  // ended does neither. The old pages' own
  // destruction ended their requests and sockets.
  function part(id) {
    const release = ofThisRun()
    const {pages, sessions} = closing
    closing = {pages: [], sessions: new Set()}
    Promise.all(pages)
      .then(release(() => Promise.all([...sessions].map((ses) => ses.closeAllConnections()))))
      .then(release(() => on({type: "parted", id})), () => {})
  }

  // The passkey picker of the passkey's page: a request that offers one
  // account is answered with it, and among several the person picks.
  function chooseAccount(event, details, callback) {
    event.preventDefault()
    let answered = false
    const answer = (id) => {
      if (answered) return
      answered = true
      callback(id ?? null)
    }
    const v = accountView
    const current = () => {
      const [top, f] = [v && v === accountView && alive(v) ? v.webContents.mainFrame : null, details.frame]
      return !!state.opening && !!top && !!f && f.processId === top.processId && f.routingId === top.routingId &&
        accountLoad(f.url, state.opening.url)
    }
    if (!current() || details.relyingPartyId !== parse(state.opening.url).hostname || details.accounts.length === 0) return answer(null)
    if (details.accounts.length === 1) return answer(details.accounts[0].credentialId)
    const names = details.accounts.map((a) => a.displayName || a.name || "A passkey")
    dialog.showMessageBox(frame, {
      type: "question", title: "CYFR", message: "Sign in as",
      buttons: [...names, "Cancel"], cancelId: names.length, defaultId: 0, noLink: true
    }).then(({response}) => answer(current() && response < names.length ? details.accounts[response].credentialId : null), () => answer(null))
  }

  /**
   * The wrapping key this computer's accounts' keys are encrypted under
   * (internal/holder WrappedBlob), as the system's key store keeps it: 32
   * random bytes drawn once, in a file of the app's own that the login
   * keychain (macOS) or the login's data protection (Windows) alone decrypts.
   * One those open no more is drawn anew, and the keys under it are lost with
   * it: each account then signs in again. "" where the key store does not
   * answer, as a keychain the person did not open does not, or there is none.
   */
  function wrappingKey() {
    if (!keyStore || !safeStorage.isEncryptionAvailable()) return ""
    const file = path.join(app.getPath("userData"), "wrapping-key")
    try {
      const key = safeStorage.decryptString(readFileSync(file))
      if (/^[A-Za-z0-9_-]{43}$/.test(key)) return key
    } catch {
      // none yet, or none the key store opens
    }
    try {
      const key = randomBytes(32).toString("base64url")
      mkdirSync(path.dirname(file), {recursive: true})
      writeFileSync(`${file}.new`, safeStorage.encryptString(key), {mode: 0o600})
      renameSync(`${file}.new`, file)
      return key
    } catch {
      say("the system's key store kept no key for this app")
      return ""
    }
  }

  // ---- cyfr ----

  let send = () => {}
  // An answer belongs to the cyfr run that asked: a teardown
  // begun under a cyfr that has since ended (a restart, a loss) releases
  // nothing and answers nobody, whatever its id, as ids start again with
  // each run.
  function ofThisRun() {
    const run = child
    return (act) => (...args) => run && child === run ? act(...args) : undefined
  }
  let readiness = null
  // Whether an update the app started opened it again (--updated), which the
  // first cyfr is told and no later one, so how it went is said once.
  let updated = app.commandLine.hasSwitch("updated")
  let quitting = false

  // A fresh cyfr in place of one that did not answer a departure in time:
  // what it says from here is the old one's no more.
  // A cyfr not trusted to have let go is killed outright, and the fresh one
  // starts only once it has exited: until then it holds the port the fresh
  // one listens on. A kill the system has not completed in RESTART_WAIT_MS
  // starts the fresh one all the same, which says so if it cannot listen.
  // Nothing starts once the app is ending.
  function restartCyfr() {
    const old = child
    child = null
    closeCard()
    clearTimeout(readiness)
    if (!old || old.exitCode !== null || old.signalCode !== null) return startCyfr()
    let started = false
    const start = () => {
      if (started) return
      started = true
      clearTimeout(bound)
      if (state.name !== "ended") startCyfr()
    }
    const bound = setTimeout(start, RESTART_WAIT_MS)
    bound.unref?.()
    old.once("exit", start)
    old.kill("SIGKILL")
  }

  function startCyfr() {
    const mine = screen
      ? spawn(cyfr, ["internal", "screen-shell"], {cwd: screen, stdio: ["pipe", "pipe", "pipe"]})
      : spawn(cyfr, ["desktop-serve", ...(updated ? ["--updated"] : [])], {stdio: ["pipe", "pipe", "pipe"], windowsHide: true})
    child = mine
    updated = false
    // A cyfr that ended before it read what main wrote it, as one that finds
    // its port taken does, is no error of main's, which the engine would
    // show a person in a dialog of its own that stops the app: its exit says
    // why it ended.
    mine.stdin.on("error", () => {})
    const heard = (event) => {
      if (child === mine) on(event)
    }
    send = (type, fields) => {
      if (child === mine && mine.stdin.writable) mine.stdin.write(toCyfr(type, fields))
    }
    // The app's cyfr says ready only once it has this, the first message.
    if (!screen) send("store", {key: wrappingKey()})
    readiness = setTimeout(() => heard({type: "gone", why: "it did not get ready"}), READY_WITHIN_MS)
    mine.stdout.setEncoding("utf8")
    const feed = lines((line) => {
      let m
      try {
        m = readFromCyfr(line)
      } catch (e) {
        return heard({type: "gone", why: `it sent ${e.reason === "size" ? "a line too long" : "something that is not its message"}`})
      }
      if (m.type === "ready" && child === mine) clearTimeout(readiness)
      heard({type: m.type, url: m.url, home: m.home, message: m})
    })
    mine.stdout.on("data", (chunk) => {
      try {
        feed(chunk)
      } catch {
        heard({type: "gone", why: "it sent a line too long"})
      }
    })
    // cyfr's own refusal, its "Error: " line, says why it ended.
    let last = ""
    let pending = ""
    mine.stderr.setEncoding("utf8")
    mine.stderr.on("data", (chunk) => {
      pending += chunk
      const whole = pending.split("\n")
      pending = whole.pop()
      for (const line of whole) {
        print(line)
        if (line.startsWith("Error: ")) last = line
      }
    })
    mine.stderr.on("end", () => {
      if (pending) print(pending)
      pending = ""
    })
    mine.on("error", (e) => heard({type: "gone", why: `it could not start (${e.message})`}))
    mine.on("exit", (code, signal) => {
      if (child === mine) closeCard()
      if (!quitting) heard({type: "gone", why: last.replace(/^Error: /, "") || `it exited (${signal ?? code})`})
    })
  }

  // ---- the app ----

  app.on("second-instance", (_event, _argv, _directory, asked) => on({type: "second-instance", quit: asked?.quit === true}))
  app.on("web-contents-created", (_event, contents) => {
    contents.on("will-attach-webview", (event) => event.preventDefault())
  })
  // A lock or cyfr's end closes every view before it opens the next, which
  // must not quit; closing the app's window quits (ensureFrame).
  app.on("window-all-closed", () => {})
  app.on("before-quit", (event) => {
    if (quitting) return
    event.preventDefault()
    on({type: "quit"})
  })

  app.whenReady().then(() => {
    // No menu: its accelerators would close the window or cover the
    // on-screen keyboard (full screen).
    // The app's pages, the account service's, its dialogs and its windows'
    // frames all follow the system, light or dark. A box's screen has no
    // system setting to follow (its session is the compositor alone): it is
    // dark, the rail, the chooser and the device's own pages alike, and a
    // CYFR's page beside the rail still shows its person's own choice, the
    // rail with it (contentScheme).
    if (screen) {
      Menu.setApplicationMenu(null)
      nativeTheme.themeSource = "dark"
    }
    // The passkeys Safari uses, through the system's own sheet. macOS gives
    // them to an app signed for the account service's domain
    // (scripts/mac-sign.mjs PASSKEY_DOMAIN) and refuses any other at once,
    // which the page says.
    if (process.platform === "darwin") app.configureWebAuthn({platformPasskeys: true})
    startCyfr()
  })

}
