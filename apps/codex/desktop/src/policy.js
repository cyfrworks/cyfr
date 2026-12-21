// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What the app's windows may load, open and be granted: decisions on
// addresses and headers alone, so each is tested without a window.
//
// Three kinds of session hold pages. The app's own, in memory, holds the
// rail and the update's card. A content session, in memory and new for each content
// opened, holds the sign-in or the chooser, and once cyfr opened it the CYFR
// selected, so no account's pages ever meet what another's left. The account
// session, in memory, holds the account service's page that takes a passkey,
// in a view of its own in the app's window, and is the one session whose user
// agent names the app.

import {isHome} from "../../../cyfr/assets/account/encoding.js"

export const LOOPBACK = "http://127.0.0.1:7340"

// The account service's one page the app shows: the one that takes a
// passkey.
const ACCOUNT_PAGE = "/account/add"

/** The passkey page's store. */
export const ACCOUNT_STORE = "cyfr-account"

/**
 * What the passkey page's user agent holds beside the engine's, by which
 * the account service's page knows the app (tests/fixtures/app_sign_in.json,
 * user_agents): no other session holds it.
 */
export const APP_AGENT = "CYFR-App/1"

/**
 * What a press on the rail asks of main, from the address the rail's page
 * navigates to, which main answers and never loads: select or menu (the
 * row's menu, with what the row calls it) of a CYFR, named by its origin,
 * name, the name a person gave it, or connect (+), box (This box, the box's
 * own CYFR, whatever its folder names now), update (the update's control or
 * the foot's Check for updates, by the step it is drawn for), account
 * (the person signed in, with the name the rail calls them, whose menu main
 * draws) or signout (Sign out, on the foot under the page). Any other address
 * is none (null).
 */
export function railPress(address) {
  const u = parse(address)
  if (!u || u.origin !== LOOPBACK || u.hash || u.username || u.password) return null
  const act = {"/rail/select": "select", "/rail/menu": "menu", "/rail/name": "name", "/rail/connect": "connect",
    "/rail/box": "box", "/rail/update": "update", "/rail/account": "account", "/rail/signout": "signout"}[u.pathname]
  if (!act) return null
  const keys = [...u.searchParams.keys()]
  if (["connect", "box", "signout"].includes(act)) return u.search === "" ? {act} : null
  if (act === "update") return stepNamed(u, act)
  const name = u.searchParams.get("name")
  if (act === "account") return keys.join() === "name" && isName(name) ? {act, name} : null
  const home = u.searchParams.get("cyfr")
  if (act === "menu") return keys.join() === "cyfr,name" && isHome(home) && name !== "" ? {act, home, name} : null
  if (act === "name") {
    return keys.join() === "cyfr,name" && isHome(home) && isName(name) ? {act, home, name} : null
  }
  return keys.length === 1 && keys[0] === "cyfr" && isHome(home) ? {act, home} : null
}


/**
 * An update's steps, each a press of its own (internal/desktop/update.go):
 * the app's, this computer's own CYFR's, and the look for a newer release.
 */
export const UPDATE_STEPS = ["app", "stack", "check"]

// The act of an address whose whole query is one of those steps, or null.
function stepNamed(u, act) {
  const step = UPDATE_STEPS.find((s) => u.search === `?step=${s}`)
  return step ? {act, step} : null
}

/**
 * What the update's card asks of main, from the address its page navigates
 * to, which main answers and never loads: start, the person's yes to the
 * question it shows, by its number, press, its Try again, by its step, close,
 * or size, how high the card is, what it stands beside (`at`: the control or
 * the person's initial) and whether it takes the keyboard. Any other address
 * is none (null).
 */
export function updatePress(address) {
  const u = parse(address)
  if (!u || u.origin !== LOOPBACK || u.hash || u.username || u.password) return null
  if (u.pathname === "/update/close") return u.search === "" ? {act: "close"} : null
  if (u.pathname === "/update/press") return stepNamed(u, "press")
  if (u.pathname === "/update/size") {
    const m = /^\?height=([1-9][0-9]{0,3})&at=(control|person)&keys=([01])$/.exec(u.search)
    return m ? {act: "size", height: Number(m[1]), at: m[2], keys: m[3] === "1"} : null
  }
  if (u.pathname !== "/update/start") return null
  const keys = [...u.searchParams.keys()]
  const offer = u.searchParams.get("offer") ?? ""
  if (keys.length !== 1 || keys[0] !== "offer" || !/^[1-9][0-9]{0,15}$/.test(offer) || !Number.isSafeInteger(Number(offer))) return null
  return {act: "start", offer: Number(offer)}
}

/** The address parsed, or null. */
export function parse(address) {
  try {
    return new URL(address)
  } catch {
    return null
  }
}

/**
 * What a window of the content's own does with a navigation to `url`:
 * of its top frame or of a frame (`target`), asked for by its top frame,
 * by a frame for itself or a frame inside it, by a frame for any other,
 * or by no frame (`asker`: "top", "frame-inside", "frame-outside",
 * "none", as the engine reports the initiator), while its top frame shows
 * `showing`. "allow" or "block".
 * The chooser is main's alone to show (chooserPath): no navigation, no
 * redirect and no frame loads it, in any window.
 * What a frame may ask, once: it may navigate itself or a frame inside it
 * to an address a frame may load, and never the top frame or a frame not
 * inside it. `state` names the CYFR main keeps to.
 */
export function contentNavigation({url, target, asker, showing}, state) {
  const u = parse(url)
  if (!u) return "block"
  if (target !== "top") return asker === "frame-outside" ? "block" : frameLoad(u, state)
  if (asker === "frame-inside" || asker === "frame-outside") return "block"
  if (chooserPath(u) || railPath(u) || updatePath(u)) return "block"
  if (u.origin === LOOPBACK) return "allow"
  // The chooser goes on to the device's pages alone: main loads the CYFR's
  // page the app's key signs in (states.js opened).
  const from = parse(showing)
  if (!state.home || (from && chooserPath(from))) return "block"
  return u.origin === state.home ? "allow" : "block"
}

// A frame of a content page: the device's pages and the selected CYFR's,
// and documents of no origin.
function frameLoad(u, state) {
  if (["about:", "blob:", "data:"].includes(u.protocol)) return "allow"
  if (chooserPath(u) || railPath(u) || updatePath(u)) return "block"
  if (u.origin === LOOPBACK) return "allow"
  if (!state.home) return "block"
  return u.origin === state.home ? "allow" : "block"
}

// Whether u is one of the chooser's addresses, the rail's or the update's
// card's, as cyfr reads them, which is unescaped: main alone loads those
// pages (its loads ask no policy), the rail and the card each in a view of
// its own, so what one says on main's behalf
// comes with main's load and no other.
const chooserPath = (u) => cyfrsOwn(u, "/bootstrap")
const railPath = (u) => cyfrsOwn(u, "/rail")
const updatePath = (u) => cyfrsOwn(u, "/update")
function cyfrsOwn(u, prefix) {
  if (u.origin !== LOOPBACK) return false
  try {
    return decodeURIComponent(u.pathname).startsWith(prefix)
  } catch {
    return true // not readable here, and cyfr may read it as the page's
  }
}

/**
 * What a content page's window.open of `address` opens, asked while the
 * content's top frame has committed the document at `by`: "child" (the
 * device's own confirmation and passkey pages, in a window of their own),
 * "external" (a web link, which the person's browser opens) or "deny".
 * A web link is an http or https address with no user name or password, of
 * an origin neither the selected CYFR's nor the device's loopback, opened
 * while the top frame shows a document of the
 * selected CYFR's origin: a chat's line, a card or a post links out, and so
 * does Settings, to the account service's pages. The
 * device's own pages (devicePage) link out too, to the terms a new account
 * accepts. No other page, the chooser's above all, opens anything outside
 * the app, and none opens the passkey's page.
 */
export function contentOpen(address, state, by = "") {
  const u = parse(address)
  if (!u) return "deny"
  if (u.origin === LOOPBACK && (u.pathname === "/confirm" || u.pathname === "/passkey")) return "child"
  if ((state.home && sameOrigin(by, state.home) || devicePage(by)) && webLink(u, state)) return "external"
  return "deny"
}

/**
 * A confirmation's one step (tests/fixtures/device_unlock.json,
 * exchange.shell.confirm.one_step): the address Prism opens names it by
 * this query, and the shell's page, once its CYFR's record said the step is
 * one, keeps this title, which its system prompt alone shows the person.
 */
export const ONE_STEP = {query: "one", value: "1", title: "CYFR one step"}

/**
 * Whether a confirmation window opened for `address` shows as it is made:
 * every one but a one step's, which shows only once its page is no one
 * step's (`oneStepPage`): the shell found the record is not one, cannot
 * read it, or the prompt did not confirm it.
 */
export function confirmationShown(address) {
  const u = parse(address)
  return !(u && u.origin === LOOPBACK && u.pathname === "/confirm" && u.searchParams.get(ONE_STEP.query) === ONE_STEP.value)
}

/** Whether a confirmation window's page, titled `title`, is a one step's. */
export const oneStepPage = (title) => title === ONE_STEP.title

/**
 * The ordinary confirmation page for a one step's address: the same
 * record, its change shown, with one Confirm. A hidden one step whose page
 * did not load is shown as this, so a person is never left with nothing.
 */
export function ordinaryConfirmation(address) {
  const u = parse(address)
  if (!u || u.origin !== LOOPBACK || u.pathname !== "/confirm") return null
  u.searchParams.delete(ONE_STEP.query)
  return u.toString()
}

// Whether the document at `by` is one of the device's pages cyfr serves
// beside the chooser's, the rail's and the update's card's.
const devicePage = (by) => {
  const u = parse(by)
  return !!u && u.origin === LOOPBACK && !chooserPath(u) && !railPath(u) && !updatePath(u)
}

// Whether u is an address of the web outside the app, for `state`'s CYFR:
// never this computer, at any port and in any spelling the parser reads
// as it (loopbackHost), and neither origin the app holds.
const webLink = (u, state) => (u.protocol === "https:" || u.protocol === "http:") && !u.username && !u.password &&
  !loopbackHost(u.hostname) && ![state.home, LOOPBACK].some((origin) => sameOrigin(u.href, origin))

// Whether two addresses are of one origin, each as the parser spells it.
const sameOrigin = (a, b) => {
  const x = parse(a)
  return !!x && x.origin !== "null" && x.origin === parse(b)?.origin
}

// Whether `host`, a hostname as the parser normalizes it (numeric and
// abbreviated IPv4 spellings already dotted, IPv6 compressed), names this
// computer: localhost or a name under it, 127.0.0.0/8, 0.0.0.0/8, ::1,
// :: or an IPv4-mapped 127.0.0.0/8 or 0.0.0.0/8.
const loopbackHost = (host) => {
  const name = host.replace(/\.$/, "")
  return name === "localhost" || name.endsWith(".localhost") || /^(127|0)\.\d+\.\d+\.\d+$/.test(name) ||
    name === "[::1]" || name === "[::]" || /^\[::ffff:(7f[0-9a-f]{2}|[0-9a-f]{1,2}):[0-9a-f]{1,4}\]$/.test(name)
}

/**
 * Whether `address` is one cyfr may have the passkey's page opened at: the
 * account service's page that takes a passkey at an https origin, with the
 * app's fragment for one attempt and no query. cyfr composes it
 * (internal/desktop/signin.go openFragment), and main is told it by cyfr
 * alone.
 */
export function accountOpens(address) {
  const u = parse(address)
  return !!u && u.protocol === "https:" && !u.username && !u.password && u.search === "" && u.pathname === ACCOUNT_PAGE &&
    u.hash.startsWith("#app=1&attempt=")
}

// Whether `u` is that page at the origin the passkey's page was opened at.
const accountPage = (u, opened) => !!u && u.origin === parse(opened)?.origin && !u.username && !u.password && u.search === "" &&
  u.pathname === ACCOUNT_PAGE

/**
 * Whether the passkey's page, opened at `opened`, may load `address` in its
 * top frame: that page at that origin with that very fragment, so the
 * attempt's own, and no other address, whoever asks.
 */
export function accountLoad(address, opened) {
  const u = parse(address)
  return accountPage(u, opened) && u.hash === parse(opened).hash
}

/**
 * The fragment the passkey's page, opened at `opened`, ended at, as its
 * address `address` says it (tests/fixtures/app_sign_in.json, dones and
 * nones), or null where it did not end.
 */
export function accountDone(address, opened) {
  const u = parse(address)
  return accountPage(u, opened) && (u.hash.startsWith("#done=") || u.hash.startsWith("#none&")) ? u.hash.slice(1) : null
}

/**
 * The fragment the passkey's page, opened at `opened`, ends at with no
 * passkey used (tests/fixtures/app_sign_in.json, nones), which main draws for
 * the person who left it: by Escape, or as main's bound ran out.
 */
export function accountNone(opened) {
  return `none&attempt=${new URLSearchParams(parse(opened)?.hash.slice(1) ?? "").get("attempt") ?? ""}`
}

/**
 * Whether a page may be granted `permission`: never a device, a capture or
 * a credential, but the camera to the chooser's code reader. `asker` is
 * what main knows of the document that asks: `chooser`, whether it is the
 * one main loaded at the chooser's address in the content's view, `top`,
 * whether its top frame asks, `url`, the address it asks from, and
 * `media`, the kinds of capture it asks for. The camera goes to that
 * document's top frame at the chooser's own address, for video and
 * nothing else; every other page is refused it, a CYFR's and the device's
 * pages, which share the chooser's origin, among them.
 */
export function grants(permission, {chooser = false, top = false, url = "", media = []} = {}) {
  if (permission === "media") {
    const u = parse(url)
    return chooser && top && !!u && u.origin === LOOPBACK && u.pathname === "/bootstrap/" && media.length > 0 &&
      media.every((kind) => kind === "video")
  }
  return permission === "clipboard-sanitized-write" || permission === "fullscreen"
}

/**
 * `text` as the app prints it: no address in it carries a fragment or a
 * query. One with a scheme keeps its origin alone, since a path carries a
 * credential too (a sign-in's ticket, a served file's); what follows an
 * address up to the next space goes with it, as either may hold any mark
 * a sentence would end an address with.
 */
export function printed(text) {
  return String(text)
    .replace(/\b([a-z][a-z0-9+.-]*:\/\/)(?:[^\s/?#@]*@)?([^\s/?#"'`<>\\]*)\S*/gi, "$1$2")
    .replace(/\bdata:\S*/gi, "data:")
    .replace(/(^|[^\w.:/~-])(\/[^\s?#]*)[?#]\S*/g, "$1$2")
}

const PASSKEYS_DENIED = "publickey-credentials-get=(), publickey-credentials-create=()"

/**
 * A response's headers as a session of `kind` ("content" or "account")
 * keeps them, for the documents made of them. Content documents, frames
 * among them, deny both passkey calls, with any feature they named first
 * kept, and run no worker, so only a document's own response makes one.
 * The passkey page's documents frame nothing, and each response of that
 * session says so: the account pages' service worker makes a document of
 * what it fetched or kept, which the engine calls no document. Each adds
 * to the document's own policies, which keep restricting it.
 * A response in a content session to a page that is gone (`pageGone`:
 * closed by a lock, or none, as a keepalive request's is once its page
 * went) sets no cookie, so none arrives in storage being forgotten.
 */
export function documentHeaders(kind, resourceType, headers, {pageGone = false} = {}) {
  if (kind === "content" && pageGone) {
    headers = Object.fromEntries(Object.entries(headers).filter(([name]) => name.toLowerCase() !== "set-cookie"))
  }
  if (kind === "content" && resourceType !== "mainFrame" && resourceType !== "subFrame") return headers
  const out = {}
  const policies = []
  const csp = []
  for (const [name, value] of Object.entries(headers)) {
    const lower = name.toLowerCase()
    if (lower === "permissions-policy") policies.push(...value)
    else if (lower === "content-security-policy") csp.push(...value)
    else out[name] = value
  }
  if (kind === "content") {
    const kept = policies.flatMap((p) => p.split(",")).map((m) => m.trim())
      .filter((m) => m && !/^publickey-credentials-(get|create)\s*=/.test(m))
    out["Permissions-Policy"] = [[...kept, PASSKEYS_DENIED].join(", ")]
    out["Content-Security-Policy"] = [...csp, "worker-src 'none'"]
  } else {
    if (policies.length) out["Permissions-Policy"] = policies
    out["Content-Security-Policy"] = [...csp, "frame-src 'none'", "worker-src 'none'"]
  }
  return out
}

/**
 * The switches the app takes on its command line: the box's screen's
 * project (screenProject), --quit, which asks the app this account runs
 * to end (app.js), and --updated, which says nothing here: an app of
 * 0.6.0-alpha.23 or before opens the release it updated itself to with it,
 * and a switch refused is an app that does not open. The engine takes every other
 * switch, from opening a debugging port to trusting any certificate, so
 * the app refuses them all. A CYFR's route is no switch: main sets it on
 * that CYFR's own stores.
 */
export const SWITCHES = ["screen-project", "quit", "updated"]

/**
 * The project the app is the box's screen for, as `--screen-project`
 * names it (`present`, and its `value`): "" for no screen, null for a
 * switch that names no project explicitly, which the app refuses. Only
 * this switch makes the app a screen, and only on Linux, where the screen
 * runs, for an absolute path with nothing to resolve: a "/" first, and no
 * . or .. after it.
 */
export function screenProject(present, value, platform) {
  if (!present) return ""
  return platform === "linux" && value.startsWith("/") && !value.split("/").some((p) => p === "." || p === "..") ? value : null
}

/**
 * The engine's resolver rule, the app's whole run: localhost and every name
 * under it, a CYFR's private address among them, are 127.0.0.1 alone, where
 * Docker publishes a CYFR on this computer, and never ::1, where any other
 * program may listen on the same port and be given that CYFR's pages,
 * tickets and cookies (cmd/local.go).
 */
export const LOCALHOST_IS_IPV4 = "MAP localhost 127.0.0.1, MAP *.localhost 127.0.0.1"

/**
 * The proxy setting of a CYFR's sessions where cyfr reaches that CYFR by
 * its link: every request to `proxy`, the SOCKS5 proxy on loopback cyfr
 * serves for that CYFR's private address alone (internal/link SOCKS),
 * which the engine asks by name. The engine's own bypass of loopback
 * names, under which it would resolve the private name itself to this
 * computer's 127.0.0.1 (LOCALHOST_IS_IPV4) and never ask the proxy, is
 * taken away, and cyfr's own pages, the chooser's and the device's at
 * LOOPBACK, are bypassed again: a later rule overrides an earlier one
 * (measured in Electron 45.4.1). Every other request is the proxy's to
 * refuse.
 */
export const linkRoute = (proxy) => ({mode: "fixed_servers", proxyRules: proxy, proxyBypassRules: `<-loopback>,${new URL(LOOPBACK).host}`})

/**
 * The first switch of `args` (the command line after the executable) the
 * app does not take, as the engine reads switches on `platform`: "-" or
 * "--" before a name, "/" too on Windows, up to an "=" and its value,
 * until a bare "--". null when every switch is one the app takes.
 */
export function unlistedSwitch(args, platform) {
  for (const arg of args) {
    if (arg === "--") return null
    const prefix = /^--?/.exec(arg) ?? (platform === "win32" ? /^\//.exec(arg) : null)
    if (!prefix) continue
    const name = arg.slice(prefix[0].length).split("=")[0].toLowerCase()
    if (!SWITCHES.includes(name)) return name || arg
  }
  return null
}

/**
 * Whether cyfr's `home` names a CYFR main opens. A route through the link
 * comes only with a CYFR's private address.
 */
export function homeMessage(m) {
  return isHome(m.home) && (!m.proxy || privateAddress(m.home))
}

/**
 * Whether `home` is a CYFR's private address, http://h-<16 base32
 * letters and digits>.localhost and a port, the one kind of CYFR a route
 * through the link is given for (linkRoute). The link's one definition of
 * the form is internal/link's name.go, whose vectors pin this one too
 * (tests/fixtures/link.json names; test/link.test.mjs).
 */
export const privateAddress = (home) => /^http:\/\/h-[a-z2-7]{16}\.localhost(:[1-9][0-9]{0,4})?$/.test(home) && isHome(home)

/**
 * Whether `name` may be a person's name for a CYFR: 1 to 40 characters on
 * one line, with no space at either end (internal/desktop isName; tests/
 * fixtures/desktop-process.json).
 */
export const isName = (name) => typeof name === "string" && name.isWellFormed() && name.trim() === name && !/\p{Cc}/u.test(name) &&
  name.length > 0 && [...name].length <= 40
