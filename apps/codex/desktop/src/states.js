// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What main does: its states, and for each event in each state what
// follows. Every event main hears, from cyfr, from a window or from the
// system, goes through `step`, which answers the next state and the
// effects main carries out in order (app.js); nothing else decides.
//
// The states:
//   starting   cyfr runs and has not said ready
//   chooser    the sign-in, the chooser or the device's pages show; main
//              keeps to no CYFR
//   proposed   cyfr proposed `home` as its `attempt` and main answered it
//              home-ready at once: nothing is made for a proposal but the
//              route to it (rerouted). It still keeps to none
//   open       cyfr committed `home`; main keeps to it, and takes no other
//   locking    a lock runs: the content is closed; it ends once cyfr's
//              locked has arrived (`barrier`) and what the lock forgets
//              is forgotten (`forgotten`); main then keeps to the CYFR it
//              kept to before the lock if locked names that same one, and
//              to none otherwise. A departure, which leaves the CYFR open
//              for another or for itself again, waits instead for both
//              cyfr's left answering its leave's id (`departing`) and the
//              end of every page of that CYFR and of its connections
//              (`parted`): no locked, no left of another id and no other
//              teardown ends it. Its deadline (DEPARTURE_MS) passed first,
//              main does not trust that cyfr to have let go: it ends it and
//              starts a fresh one, which opens nothing by itself (`unleft`)
//   ended      cyfr is gone and the app quits; nothing opens again
//
// The account is the app's, and cyfr's to open and close: `signedIn` is
// whether its key is open there, as ready (by the rail's address), signed-in
// and signed-out say it. Signed in, the rail and the chooser show; otherwise
// the sign-in alone, with no rail. On the box's screen it is always so: what
// is locked there is each CYFR's own page.
//
// `opening` is the passkey page's one opening, cyfr's account, by its number
// and its address: the account service's page that takes a passkey and puts
// this computer's key on the person's account, shown in the app's window in
// place of the sign-in, in a view and a store of its own. That view loads that
// address and nothing else, whoever asks; no page opens it. It ends once: at
// the fragment its page ends at, done or none, which cyfr is told whole
// (account-done) and judges, at the none main draws as the person leaves it,
// by Escape or as main's bound runs out, whatever the page does (account-left),
// or as the view does not show its page or keep it (account-failed), which
// cyfr tells the person; each way the sign-in it stood over shows again, as
// it stands, saying "Signing you in" until cyfr has judged: signed in, or
// not, the sign-in's page then saying why (not-signed-in), which it shows
// again where it stands, keeping what its page holds. That is no sign-out:
// the sign-in's pages are the same.
//
// A lock is the device's, never the computer's: the app does not lock
// when the computer locks or sleeps, when a page is lost (it is shown
// again) or as it quits. cyfr's locked, unasked, says the session at the CYFR
// open ended: the content's storage is forgotten with it, as every storage
// here is memory's, and the chooser shown next opens that CYFR again by the
// account's key. So does a page of the CYFR that did not load, and one the
// CYFR sent to its sign-in page, each a departure that comes back to it.
//
// The rail is main's: cyfr serves its page and its read alone, and every
// press there is a navigation main answers (ACTS, window "rail") and never
// loads. In the app it is the list of CYFRs at the window's left while the
// list holds one (`listed`, as cyfr tells it), and a foot under the page
// while it holds none, with the account's name, Sign out and the update's control;
// the content keeps its page either way. Selecting another CYFR leaves the
// one open (a departure) and then shows the chooser connecting to it;
// Connect (+) leaves it the same way; Rename and Forget are the row's menu,
// which main draws, and whose Forget it confirms with the person, then
// leaves that CYFR if it is open, and only then tells cyfr to forget it.
// The person at the list's foot has a menu main draws too: their name,
// Check for updates and Sign out.
//
// An update's control is on the rail, and cyfr decides what it says and
// does (internal/desktop/update.go): a press names the step it was drawn for,
// which main sends as update-pressed. What the control has no room for is a
// card, cyfr's page in a view of its own beside the rail, over the content,
// which main shows and closes as cyfr says (update-shown, update-hidden). Its
// yes names the question it shows by its number, which main sends as update;
// its close is told to cyfr, which then says it is hidden. The card goes too
// as the cyfr that served it ends (app.js).
//
// The box's screen (`screen`, its project; app.js) is the same rail and
// chooser, and what only the box has: This box on
// the rail (`box`), the CYFR its folder names, opened by the chooser; no
// setup on this computer; the device's own pages at each CYFR, which unlock
// it. There every lost or failed
// page ends in a lock: a page lost, the content's or a confirmation's, and
// a failed load of the device's own page are each a lock, and so is cyfr's
// end, after which the app quits, to be started again locked; on a desktop
// a lost page is shown again and a lost confirmation is closed alone. A
// CYFR's page whose load failed there is no lock: the content window shows
// the chooser saying so (`unanswered`), and nothing is closed or forgotten.
// Its
// last lock, at cyfr's end, says ending in place of locked: main closes at
// once and ends as at cyfr's end, settling no lock, so whatever is still to
// arrive (a forget answered, the exit), no window opens for a cyfr that is
// going.
//
// What the chooser tells is main's alone to decide: a notice comes with a
// load of the chooser main makes for what it observed (chooser, back),
// and no page can make such a load (policy.js chooserPath, bootstrap.go's
// script).
//
// What main takes for the person pressing something is in ACTS, and
// nowhere else.
//
// `notices` is what main has to tell and the person has not yet gone on
// from, each a notice of the chooser's by its name, with the CYFR it is of
// after it where its words name one: every lock carries it, and the chooser
// shows it and stays. Only a way on taken from the chooser, its top frame leaving it,
// clears it.
//
// The effects (app.js carries each out at once, in order):
//   close                    destroy every content and confirmation view
//   part {id}                once every page close destroyed is gone and
//                            its sessions' connections are closed,
//                            answers parted with id
//   deadline {id}            answers late with id after DEPARTURE_MS
//   restart                  end cyfr and start a fresh one
//   forget                   clear the content session's storage; answers
//                            a forgot event
//   rail {url}               show the rail's page at url, beside the content
//                            or under it (listed)
//   account {url}, unaccount  the passkey's page at url in the app's window,
//                            in place of what the content shows, or closed
//   update {url}             show the update's card, at url, beside the rail
//   sized {height, at, keys}  the card's height, what it stands beside, and
//                            whether it takes the keyboard
//   unupdate                 close the card
//   menu {home}              the row's menu of the CYFR at home, which
//                            answers rename-chosen, or forget-confirmed once
//                            the person chose Forget and confirmed it
//   account-menu {name}      the person's, named name, which answers
//                            check-chosen or sign-out-chosen
//   listed                   the rail as the list (true), or as the foot
//                            under the page (false), in the app
//   rename {home}            the rail's row of that CYFR takes a name
//   route {proxy}            give the content's session the route to the CYFR
//                            proposed or kept to (policy.js linkRoute),
//                            or with "" its own setting back (rerouted);
//                            a content session made while main keeps to
//                            that CYFR is given it too (routeOf)
//   send {type, fields}      a message to cyfr
//   signin                   open the content at the sign-in; with
//                            "again", the sign-in's page shown again where
//                            it stands, keeping what it holds, where it
//                            still is
//   chooser {notices}        open the content at the chooser; with
//                            connect, connecting to that CYFR; with way
//                            "box", at This box, on the box's screen
//   back {notices}           show the chooser, a document of main's load,
//                            in the content window as it stands
//   page {url}               load url, the CYFR's, in the content window
//   end {why}                kill cyfr and tell the person (never on the
//                            box's screen)
//   quit                     once forgotten, or the wait for it is up,
//                            shut cyfr down and quit; on the box's screen
//                            the app's one end, at once (app.js)
//   reload                   load the content window's page again
//   show                     bring the content window forward
//   external {url}           open url in the person's browser
//   say {line}

import {LOOPBACK, accountDone, accountLoad, accountNone, accountOpens, contentNavigation, contentOpen, homeMessage, parse, railPress, updatePress} from "./policy.js"

/** How long a departure waits for cyfr's left and the old pages' end. */
export const DEPARTURE_MS = 20_000

/** The state main starts in. */
export function initial(screen = "") {
  return {name: "starting", screen, readyURL: "", signedIn: false, listed: false, opening: null, home: "", proxy: "",
    notices: [], leaves: 0, seen: 0}
}

/**
 * The proxy a content session made in state `s` routes the CYFR main
 * proposed or keeps to through, where cyfr reaches it by its link (home's
 * proxy), or "": the CYFR's own and no other.
 */
export const routeOf = (s) => s.home ? s.proxy ?? "" : ""

/** What main keeps to in state `s`, as the policies read it. */
export const kept = (s) => ({home: s.name === "open" ? s.home : ""})

// What the content shows where no CYFR is open: the chooser, as `how` says,
// or with nobody signed in the sign-in.
const front = (s, how) => s.signedIn ? how : {signin: true}

// Into ended, the way every end goes: close, then `last`.
function ending(s, last) {
  return {state: {...s, name: "ended"}, do: [{unaccount: true}, {close: true}, last]}
}
// cyfr's end, or the app's at what cyfr said, for why: on the box's screen
// the app's one end (quit), after the sentence, which its launcher answers
// with a start, locked; elsewhere cyfr is killed and a message says why.
const stopped = (s, why) => ending(s, s.screen ? {say: `cyfr ended: ${why}`, quit: true} : {end: why})
const same = (s, effects = []) => ({state: s, do: effects})
// A second launch with --quit (app.js), which ends the app as a quit
// does; on the box's screen its service is stopped instead, and the app is
// shown as at any second launch.
const askedToQuit = (s, e) => e.type === "second-instance" && e.quit === true && !s.screen
const adding = (notices, notice) => !notice || notices.includes(notice) ? notices : [...notices, notice]
export const atChooser = (url) => {
  const u = parse(url)
  return !!u && u.origin === LOOPBACK && u.pathname === "/bootstrap/"
}
const atRail = (url) => {
  const u = parse(url)
  return !!u && u.origin === LOOPBACK && u.pathname === "/rail/"
}
const atUpdate = (url) => {
  const u = parse(url)
  return !!u && u.origin === LOOPBACK && u.pathname === "/update/"
}
// What a press on the rail may do now: nothing while cyfr starts, or a lock
// or a departure runs. A proposal, which cyfr may never commit (a Connect
// refused), is left by the press as a CYFR open is (away).
const railFree = (s) => ["chooser", "proposed", "open"].includes(s.name)
// Whether an update may be pressed: on the box's screen only with a CYFR
// open, its device unlocked.
const updates = (s) => !s.screen || s.name === "open"
// A press that goes somewhere, selecting a CYFR or a way beside them, is
// taken while a departure runs too: the departure goes there, the last
// press winning (away).
const railMoves = (s) => railFree(s) || s.name === "locking" && !!s.departing
const departingTo = (s, e) => railMoves(s) && e.window === "rail" && ["select", ...railWays(s)].includes(railPress(e.url)?.act)
// The rail's ways beside its CYFRs, by place: Connect (+), and This box on
// the box's screen.
const railWays = (s) => s.screen ? ["connect", "box"] : ["connect"]

/**
 * The pages the chooser may link to, Docker's own on installing it, each
 * opened in the person's browser and never in the app's window
 * (tests/fixtures/desktop-process.json external_pages).
 */
export const EXTERNAL = ["https://www.docker.com/products/docker-desktop/", "https://docs.docker.com/engine/install/"]
// The engine's code for a load given up: replaced, stopped or refused.
export const ABORTED = -3

/**
 * Every decision main takes from a navigation as the person pressing
 * something, by name: the window it is pressed in, the document that
 * offers it (`by`, asked of the one that began the navigation), where it
 * goes (`to`) and what follows (`then`). `pressed` is their one rule.
 */
export const ACTS = {
  // A CYFR of the rail, selected: the one open is shown; another is
  // opened by the chooser, connecting to it, once the one open is left.
  select: {window: "rail", by: (_, url) => atRail(url),
    to: (s, e) => railMoves(s) && railPress(e.url)?.act === "select",
    then: (s, e) => {
      const home = railPress(e.url).home
      if (s.name === "open" && s.home === home) return {state: s, allow: false, do: [{show: true}]}
      return {...away(s, {connect: home}), allow: false}
    }},
  // Connect (+) and This box, on the rail: the chooser at that way, once the
  // CYFR open is left.
  connect: {window: "rail", by: (_, url) => atRail(url),
    to: (s, e) => railMoves(s) && railWays(s).includes(railPress(e.url)?.act),
    then: (s, e) => {
      const act = railPress(e.url).act
      return {...away(s, {way: act === "connect" ? "add" : act}), allow: false}
    }},
  // The update's control on the rail, signed in or not, or the foot's Check
  // for updates: cyfr is told the step it was drawn for.
  update: {window: "rail", by: (_, url) => atRail(url),
    to: (s, e) => railFree(s) && updates(s) && railPress(e.url)?.act === "update",
    then: (s, e) => ({state: s, allow: false, do: [{send: {type: "update-pressed", fields: {step: railPress(e.url).step}}}]})},
  // The card's Try again, the same press.
  again: {window: "update", by: (_, url) => atUpdate(url),
    to: (s, e) => updates(s) && updatePress(e.url)?.act === "press",
    then: (s, e) => ({state: s, allow: false, do: [{send: {type: "update-pressed", fields: {step: updatePress(e.url).step}}}]})},
  // The question's yes, from the card's own page alone: cyfr is told its
  // number, and starts only what the question it shows under it asked.
  start: {window: "update", by: (_, url) => atUpdate(url),
    to: (s, e) => updates(s) && updatePress(e.url)?.act === "start",
    then: (s, e) => ({state: s, allow: false, do: [{send: {type: "update", fields: {offer: updatePress(e.url).offer}}}]})},
  // The card closed, by the person or as its line has stood its while.
  close: {window: "update", by: (_, url) => atUpdate(url),
    to: (s, e) => updatePress(e.url)?.act === "close",
    then: (s) => ({state: s, allow: false, do: [{send: {type: "update-closed"}}]})},
  // How high the card's page is, which main lays its view out by.
  size: {window: "update", by: (_, url) => atUpdate(url),
    to: (s, e) => updatePress(e.url)?.act === "size",
    then: (s, e) => {
      const {height, at, keys} = updatePress(e.url)
      return {state: s, allow: false, do: [{sized: {height, at, keys}}]}
    }},
  // A row's menu on the rail, which main draws (rename-chosen,
  // forget-confirmed).
  menu: {window: "rail", by: (_, url) => atRail(url),
    to: (s, e) => railFree(s) && railPress(e.url)?.act === "menu",
    then: (s, e) => ({state: s, allow: false, do: [{menu: {home: railPress(e.url).home, name: railPress(e.url).name}}]})},
  // The name a person gave a CYFR in its row (rename).
  name: {window: "rail", by: (_, url) => atRail(url),
    to: (_, e) => railPress(e.url)?.act === "name",
    then: (s, e) => {
      const {home, name} = railPress(e.url)
      return {state: s, allow: false, do: [{send: {type: "name", fields: {home, name}}}]}
    }},
  // The person at the list's foot: their menu, named as the rail names them.
  account: {window: "rail", by: (_, url) => atRail(url),
    to: (s, e) => !s.screen && s.signedIn && railPress(e.url)?.act === "account",
    then: (s, e) => ({state: s, allow: false, do: [{"account-menu": {name: railPress(e.url).name}}]})},
  // Sign out, on the foot under the page.
  signout: {window: "rail", by: (_, url) => atRail(url),
    to: (s, e) => !s.screen && s.signedIn && railPress(e.url)?.act === "signout",
    then: (s) => ({state: s, allow: false, do: [{send: {type: "sign-out"}}]})},
  // Docker's page on installing it, linked from the chooser. The box's
  // screen sets nothing up, and has none.
  external: {window: "content", by: (_, url) => atChooser(url),
    to: (s, e) => !s.screen && EXTERNAL.includes(e.url),
    then: (s, e) => ({state: s, allow: false, do: [{external: {url: e.url}}]})},
  // A way on from the chooser on the box's screen: the device's pages.
  onward: {window: "content", by: (_, url) => atChooser(url),
    to: (s, e) => contentNavigation(e, kept(s)) === "allow",
    then: (s) => ({state: {...s, notices: []}, allow: true, do: []})}
}

// The act navigation `e` is, if any: none is a redirect, and each is begun
// by the top frame's own document, the one that offers it, at its origin.
// The engine keeps naming that frame as a redirect's initiator, so the
// initiator alone proves no press.
function pressed(s, e) {
  if (e.redirect || e.target !== "top" || e.asker !== "top") return undefined
  return Object.values(ACTS).find((act) => act.window === e.window && act.by(s, e.by, e) && act.to(s, e))
}

// Whether a load main allows is the CYFR sending one of its pages, in the
// app's content, to its sign-in page: the session those pages hold has
// ended, and the app's key opens another. A CYFR that sends the page its
// ticket was spent on there (/auth/) is left there: another ticket would end
// the same way.
function sentToSignIn(s, e) {
  if (s.screen || e.window !== "content" || e.target !== "top") return false
  const [to, from] = [parse(e.url), parse(e.showing)]
  return !!to && to.origin === kept(s).home && to.pathname === "/login" &&
    !!from && from.origin === to.origin && from.pathname !== "/login" && !from.pathname.startsWith("/auth/")
}

// A lock from state s: the content closes at once. cyfr is told, unless
// it said locked itself (`heard`, its message): that is then the barrier
// passed and the device's session ended, which is forgotten. A lock while
// a CYFR is proposed holds on to that proposal: cyfr
// may have committed it as the lock began, its opened crossing the lock,
// and its locked then names it, which main keeps to (settle) as cyfr does.
function lock(s, why, heard = null) {
  const before = s.name === "proposed" ? {home: s.home} : kept(s)
  const next = {...s, name: "locking", before, barrier: heard !== null, keep: heard, forgotten: heard === null}
  return {state: next, do: [{say: `locked: ${why}`}, {close: true}, ...(s.screen ? [{unupdate: true}] : []),
    heard ? {forget: true} : {send: {type: "lock"}}]}
}

// Away from what the content shows, to `then`: the chooser, connecting to
// a CYFR (connect) or at a way (way), telling something (notice), or a CYFR
// forgotten (forget). From a
// CYFR open that is a departure: its pages close at once, cyfr is told to
// leave it, numbered as this run's next departure, and `then` follows
// only once cyfr's left names that number and those pages and their
// connections have ended (parted), within DEPARTURE_MS. So is it from one
// proposed, which cyfr may have committed meanwhile. From the chooser `then`
// follows at once.
function away(s, then, why = "the person chose another") {
  // A departure under way goes where the last press says, once it ends.
  if (s.name === "locking" && s.departing) return {state: {...s, then}, do: []}
  if (!["open", "proposed"].includes(s.name)) return beyond(s, then, [{close: true}])
  const id = s.leaves + 1
  const next = {...s, name: "locking", before: kept(s), barrier: false, keep: null, forgotten: true,
    leaves: id, departing: id, parted: false, then}
  return {state: next, do: [{say: `left: ${why}`}, {close: true}, {part: {id}},
    {send: {type: "leave", fields: {id}}}, {deadline: {id}}]}
}

// What follows a way away from the content, in chooser state `s`.
function beyond(s, {notice, ...then}, effects = []) {
  const notices = adding([], notice)
  const next = {...s, name: "chooser", home: "", proxy: "", notices}
  if (then.forget) return {state: next, do: [...effects, {send: {type: "forget", fields: {home: then.forget}}}, {chooser: []}]}
  return {state: next, do: [...effects, {chooser: notices, ...then}]}
}

// A lock past its barrier that has forgotten what it forgets: main keeps to the
// CYFR it kept to before the lock when cyfr's locked names that same one,
// and to none otherwise, and shows the chooser. A locked never gives main
// a CYFR it did not keep to already.
function settle(s) {
  if (s.departing) return s.departed && s.parted ? beyond(chooserOf(s), s.then) : same(s)
  if (!s.barrier || !s.forgotten) return same(s)
  const again = !!s.keep.home && s.keep.home === s.before.home
  const next = {...chooserOf(s), ...(again ? {name: "open", home: s.keep.home, proxy: s.proxy} : {})}
  return {state: next, do: [front(next, {chooser: s.notices})]}
}

// The chooser's state, main keeping to none.
const chooserOf = (s) => ({name: "chooser", screen: s.screen, readyURL: s.readyURL, railURL: s.railURL,
  updateURL: s.updateURL, signedIn: s.signedIn, listed: s.listed, opening: s.opening, home: "", proxy: "", notices: s.notices, leaves: s.leaves,
  seen: s.seen})

// The passkey page's opening ended without its page's answer: cyfr is told,
// and the sign-in shows again, which says why once cyfr has.
const failed = (s) => s.opening
  ? {state: {...s, opening: null}, do: [{unaccount: true}, {send: {type: "account-failed", fields: {id: s.opening.id}}}]} : same(s)

// The passkey page's opening ended at fragment, its page's or main's own: cyfr
// judges it, and the sign-in it stood over shows again.
const ended = (s, fragment) =>
  ({state: {...s, opening: null}, do: [{unaccount: true}, {send: {type: "account-done", fields: {id: s.opening.id, fragment}}}]})

/**
 * The state after event `e` in state `s`, and the effects that carry it
 * out: {state, do: [effect]}.
 */
export const step = (s, e) => rerouted(s, advance(s, e))

// A CYFR opens in the content's session, memory's, which shows the chooser
// first: it is given the route of a CYFR proposed
// with one, and its own setting back as soon as main keeps to no CYFR with
// one (a proposal that opened nothing, a newer one with none, a lock or a
// departure that keeps to none), so no dead route outlives its CYFR there.
function rerouted(s, next) {
  const [was, now] = [routeOf(s), routeOf(next.state)]
  if (was === now || next.state.name === "ended") return next
  return {...next, do: [{route: {proxy: now}}, ...next.do]}
}

function advance(s, e) {
  // Once ended, only quitting does anything: the app goes.
  if (s.name === "ended") return same(s, e.type === "quit" || askedToQuit(s, e) ? [{quit: true}] : [])
  switch (e.type) {
    // ---- cyfr ----
    case "ready": {
      // The box's screen shows the rail and the update's card as a desktop does.
      const rail = e.message?.rail ?? ""
      const update = e.message?.update ?? ""
      if (s.name !== "starting" || !e.url.startsWith(LOOPBACK + "/bootstrap/#token=") || (s.screen ? !railURL(rail) : rail && !railURL(rail)) ||
        !update.startsWith(LOOPBACK + "/update/#read=")) {
        return stopped(s, "its first page was not the chooser")
      }
      // A fresh cyfr's list holds none until it says so (listed), as after
      // a sign-out: one started again asks for the key before it has a list.
      const next = {...s, name: "chooser", readyURL: e.url, railURL: rail, updateURL: update, signedIn: rail !== "", listed: false}
      return {state: next, do: [{say: "ready"}, ...(s.listed ? [{listed: false}] : []), railShown(next), front(next, {chooser: s.notices})]}
    }
    // The account's key open: the app shows its CYFRs.
    case "signed-in": {
      const rail = e.message?.rail ?? ""
      if (s.name === "starting" || s.screen || !railURL(rail)) return stopped(s, "it signed in where nobody could")
      const next = {...chooserOf(s), signedIn: true, opening: null, railURL: rail}
      return {state: next, do: [{say: "signed in"}, {unaccount: true}, {close: true}, railShown(next), {chooser: s.notices}]}
    }
    // No account's key open, for whatever reason, or a sign-in that came to
    // nothing: the sign-in alone shows, loaded anew for what it has to say.
    case "signed-out": {
      if (s.name === "starting" || s.screen) return stopped(s, "it signed out where nobody could")
      const next = {...chooserOf(s), signedIn: false, listed: false, opening: null, railURL: "", notices: []}
      return {state: next, do: [{say: "signed out"}, {unaccount: true}, {close: true}, ...(s.listed ? [{listed: false}] : []),
        railShown(next), {signin: true}]}
    }
    // An opening came to nothing, which the sign-in's page now says: shown
    // again where it stands, its pages the same. One while another opening
    // is under way, or once somebody signed in, changes nothing.
    case "not-signed-in":
      return !s.signedIn && !s.screen && s.name === "chooser" && !s.opening ? same(s, [{signin: "again"}]) : same(s)
    // The passkey's page, opened for the person's press on the sign-in, in
    // its place.
    case "account":
      if (s.name !== "chooser" || s.signedIn) return same(s) // from before a sign-in
      if (!accountOpens(e.message.url)) return stopped(s, "it named an account page this app does not open")
      return same({...s, opening: {id: e.message.id, url: e.message.url}}, [{account: {url: e.message.url}}])
    case "home": {
      const m = e.message
      // An attempt's number only goes up: a home not above the highest
      // proposed, and the one queued, changes nothing, in any state.
      if (Number.isSafeInteger(m.attempt) && m.attempt <= s.seen) return same(s)
      const seen = Number.isSafeInteger(m.attempt) ? m.attempt : s.seen
      // From before the lock, or before the account signed out.
      if (s.name === "locking" || !s.signedIn && s.name === "chooser") return same({...s, seen})
      if (!["chooser", "proposed"].includes(s.name) || !homeMessage(m)) {
        return stopped(s, "it named a CYFR this app does not open")
      }
      return {state: {...s, name: "proposed", home: m.home, attempt: m.attempt, seen, proxy: m.proxy ?? ""},
        do: [{say: `home: ${m.home}`}, {send: {type: "home-ready", fields: {home: m.home, attempt: m.attempt}}}]}
    }
    case "opened":
      if (s.name === "locking" || !s.signedIn && s.name === "chooser") return same(s) // from before the lock, or the sign-out
      if (s.name !== "proposed" || e.home !== s.home || e.message.attempt !== s.attempt ||
        (s.screen ? e.url !== undefined : parse(e.url)?.origin !== s.home)) {
        return stopped(s, "it opened a CYFR this app was not keeping to")
      }
      // The app loads the CYFR's page its key signs in; on the box's screen
      // the chooser goes on to the device's pages.
      return s.screen ? same({...s, name: "open"}) : same({...s, name: "open", notices: []}, [{page: {url: e.url}}])
    case "locked": {
      const m = e.message
      if (s.name === "starting") return same(s)
      // The lock a leave makes says it too: the departure waits for left.
      if (s.name === "locking" && s.departing) return same(s)
      if (s.name === "locking") return settle({...s, barrier: true, keep: m})
      return lock(s, "the device locked", m)
    }
    case "left":
      if (s.name !== "locking" || !s.departing || s.departed || e.message.id !== s.departing) return same(s)
      return settle({...s, departed: true})
    // The pages of the CYFR left, and their connections, have ended.
    case "parted":
      if (s.name !== "locking" || !s.departing || s.parted || e.id !== s.departing) return same(s)
      return settle({...s, parted: true})
    // The departure's deadline: a cyfr that did not answer in time is ended
    // and a fresh one started, which reads the list and opens nothing by
    // itself: the chooser it shows says why (unleft), so it resumes none.
    case "late":
      if (s.name !== "locking" || !s.departing || e.id !== s.departing) return same(s)
      // What the rail shows stays until the fresh cyfr is ready.
      return {state: {...initial(s.screen), listed: s.listed, notices: adding(s.notices, "unleft")},
        do: [{say: "cyfr did not let go of the CYFR left in time: starting it again"}, {restart: true}]}
    case "ending":
      return step(s, {type: "gone", why: "the screen shell is ending"})
    case "gone":
      return stopped(s, e.why)

    // ---- the system, the windows, the person ----
    case "forgot":
      return s.name !== "locking" || s.departing ? same(s) : settle({...s, forgotten: true})
    // The person chose Forget in a row's menu and confirmed it: the CYFR
    // is left first if it is open or proposed. On the box's screen the CYFR
    // open is not forgotten from its own row (cyfr refuses it): from This box.
    case "forget-confirmed":
      if (!railFree(s) || !e.home) return same(s)
      if (s.screen && s.name === "open" && s.home === e.home) return same(s)
      return ["open", "proposed"].includes(s.name) && s.home === e.home ? away(s, {forget: e.home})
        : same(s, [{send: {type: "forget", fields: {home: e.home}}}])
    case "rename-chosen":
      return same(s, s.signedIn && e.home ? [{rename: {home: e.home}}] : [])
    case "sign-out-chosen":
      return same(s, s.signedIn && !s.screen ? [{send: {type: "sign-out"}}] : [])
    // Check for updates in the person's menu, as on the foot.
    case "check-chosen":
      return same(s, railFree(s) && !s.screen ? [{send: {type: "update-pressed", fields: {step: "check"}}}] : [])
    // What cyfr has to say of an update, beside its control.
    case "update-shown":
      return same(s, s.updateURL ? [{say: "an update's card shows"}, {update: {url: s.updateURL}}] : [])
    case "update-hidden":
      return same(s, [{unupdate: true}])
    // Whether the account's list of CYFRs holds any, as cyfr reads it: the
    // rail as the list, or as the foot under the page. The box's screen
    // always shows the list.
    case "listed":
    case "unlisted": {
      const listed = e.type === "listed"
      if (s.screen || s.listed === listed) return same(s)
      return same({...s, listed}, [{listed}])
    }
    case "lost":
      if (!s.screen) return same(s, e.window === "child" ? [] : [{reload: true}])
      return ["starting", "locking"].includes(s.name) ? same(s)
        : lock(s, e.window === "child" ? "a confirmation's page was lost" : "the page was lost")
    case "quit":
      return ending(s, {quit: true})
    case "second-instance":
      return askedToQuit(s, e) ? ending(s, {quit: true}) : same(s, [{show: true}])
    case "load-failed":
      if (s.screen && e.code !== ABORTED && parse(e.url)?.origin === LOOPBACK && !["starting", "locking"].includes(s.name)) {
        return lock(s, `the device's own page did not load (${e.code})`)
      }
      if (e.code === ABORTED || s.name !== "open" || parse(e.url)?.origin !== s.home) return same(s)
      return s.screen ? same(s, [{say: `unanswered: the CYFR's page did not load (${e.code})`}, {back: adding(s.notices, `unanswered ${s.home}`)}])
        : away(s, {connect: s.home}, `the CYFR's page did not load (${e.code})`)
    // A content session could not be given the route of the CYFR main
    // keeps to by its link (app.js): nothing of that CYFR's loaded there,
    // and loading it without the route would send its requests to this
    // computer's own loopback. It is closed, and the chooser says
    // why (unrouted).
    case "unrouted": {
      if (!routeOf(s) || ["starting", "locking"].includes(s.name)) return same(s)
      const notice = `unrouted ${s.home}`
      return s.screen ? lock({...s, notices: adding(s.notices, notice)}, "the way to the CYFR could not be set")
        : away(s, {notice}, "the way to the CYFR could not be set")
    }

    // A load in a window of the content's own (the content window or a
    // confirmation window). Nothing loads before ready or while locking.
    case "navigate": {
      if (["starting", "locking"].includes(s.name) && !departingTo(s, e)) return {state: s, allow: false, do: []}
      const act = pressed(s, e)
      if (act) return act.then(s, e)
      // The rail's page and the card's load nothing: a press is an act
      // or nothing.
      if (e.window === "rail" || e.window === "update") return {state: s, allow: false, do: []}
      if (contentNavigation(e, kept(s)) !== "allow") return {state: s, allow: false, do: []}
      if (sentToSignIn(s, e)) return {...away(s, {connect: s.home}, "the CYFR ended its pages' session"), allow: false}
      return {state: s, allow: true, do: []}
    }
    // A window.open of the content's page (`by`, the document its top
    // frame committed): the device's confirmation windows, or a web link of
    // the CYFR open's own page or of the device's
    // (its terms), which the person's browser opens and the app never does.
    // The box's screen has no browser of the person's.
    case "open-window": {
      if (["starting", "locking"].includes(s.name)) return {state: s, open: "deny", do: []}
      const what = contentOpen(e.url, kept(s), e.by)
      return {state: s, open: what === "child" ? "child" : "deny",
        do: what === "external" && !s.screen ? [{external: {url: e.url}}] : []}
    }

    // ---- the passkey's page ----

    // A navigation its top frame started, however it began (the page's own,
    // a reload, a history move, a change of fragment): its opening's own
    // addresses or its page's answer, or the opening ends.
    case "account-started":
      return s.opening && (accountLoad(e.url, s.opening.url) || accountDone(e.url, s.opening.url) !== null) ? same(s) : failed(s)
    // What can still be refused before its request is sent. A frame loads
    // nothing and ends nothing, ever.
    case "account-navigate": {
      if (e.target !== "top") return {state: s, allow: false, do: []}
      return s.opening && accountLoad(e.url, s.opening.url) ? {state: s, allow: true, do: []} : {...failed(s), allow: false}
    }
    // Its page changed its own address without loading another, which is how
    // it ends (tests/fixtures/app_sign_in.json, dones and nones): cyfr judges
    // what it says, against the attempt it drew, and the sign-in shows in its
    // place.
    case "account-landed": {
      const fragment = s.opening ? accountDone(e.url, s.opening.url) : null
      return fragment === null ? same(s) : ended(s, fragment)
    }
    // The person left it, by Escape or as main's bound ran out: the none
    // its page would end at.
    case "account-left":
      return s.opening ? ended(s, accountNone(s.opening.url)) : same(s)
    // Its page lost, a load of it failed, or not loaded in time.
    case "account-failed":
      return failed(s)
  }
  return same(s)
}

const railURL = (url) => url.startsWith(LOOPBACK + "/rail/#read=") && url.length > (LOOPBACK + "/rail/#read=").length
// The rail shown in state `s`: its page's address, whose one read token is the
// update's card's too, so with nobody signed in, where cyfr gives the rail no
// address, main makes it from the card's and says that there is no list to
// read.
const railShown = (s) => ({rail: {url: s.railURL ||
  `${LOOPBACK}/rail/#read=${new URLSearchParams(parse(s.updateURL).hash.slice(1)).get("read")}&signed=out`}})
