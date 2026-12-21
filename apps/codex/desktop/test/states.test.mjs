// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What main does (src/states.js): each event in each state, as the
// effects step answers.

import assert from "node:assert/strict"
import {test} from "node:test"

import {readFileSync} from "node:fs"

import {ACTS, EXTERNAL, initial, step} from "../src/states.js"

const READY = "http://127.0.0.1:7340/bootstrap/#token=dG9rZW4"
const HOME = "https://cyfr.example.com"
const ACCOUNT = "https://cyfr.run"
// The project the box's screen runs for.
const BOX = "/home/ana/cyfr"
// A CYFR's page the app's key signs in, as cyfr names it in opened.
const SIGNED = "/auth/device/complete#dGlja2V0"
const home = (h = HOME, attempt = 1) => ({type: "home", message: {type: "home", home: h, attempt}})
// cyfr's left answering the leave numbered id.
const leftOf = (id) => ({type: "left", message: {type: "left", id}})
// cyfr's opened of h, the proposal numbered attempt: in the app with the
// page main loads, and on the box's screen (boxOpened) with none.
const openedAt = (h = HOME, attempt = 1, url = h + SIGNED) => ({type: "opened", home: h, url, message: {type: "opened", home: h, attempt, url}})
const boxOpened = (h = HOME, attempt = 1) => ({type: "opened", home: h, message: {type: "opened", home: h, attempt}})
const locked = (h = "") => ({type: "locked", message: h ? {type: "locked", home: h} : {type: "locked"}})

// The state after events from the start, in the app or on the box's screen
// (`screen`), and every effect on the way.
function run(events, screen = "") {
  let s = initial(screen)
  const effects = []
  for (const e of events) {
    const next = step(s, e)
    s = next.state
    effects.push(...next.do)
  }
  return {s, effects, kinds: effects.map((e) => Object.keys(e)[0])}
}

const RAIL = "http://127.0.0.1:7340/rail/#read=cmVhZA"
const UPDATE = "http://127.0.0.1:7340/update/#read=cmVhZA"
// The token the rail reads the update's control with, at its address's end.
const READS = "&update=cmVhZA"
// cyfr ready with the app's account signed in, as the rail's address says;
// the box's screen's is the same, its rail always there.
const ready = {type: "ready", url: READY, message: {type: "ready", url: READY, rail: RAIL, update: UPDATE}}
// cyfr ready with nobody signed in.
const signInReady = {type: "ready", url: READY, message: {type: "ready", url: READY, update: UPDATE}}
const signedIn = {type: "signed-in", message: {type: "signed-in", rail: RAIL}}
const signedOut = {type: "signed-out", message: {type: "signed-out"}}
const listed = {type: "listed", message: {type: "listed"}}
// Begun by the document showing, unless `over` says another began it.
const navigate = (over) => ({type: "navigate", window: "content", url: HOME + "/", target: "top", asker: "top", showing: READY,
  by: over.showing ?? READY, ...over})
// The content window's top frame given HOME, as the device's pages open it.
const given = navigate({showing: "http://127.0.0.1:7340/"})
// A page of HOME's sent by it to its sign-in page.
const toSignIn = navigate({url: HOME + "/login?error=signed_out", showing: HOME + "/threads", redirect: true})
// What main locks for on the box's screen: a page lost there.
const lost = {type: "lost"}
const forgot = {type: "forgot"}
const proposed = [ready, home()]
const open = [...proposed, openedAt(HOME)]
const boxOpen = [...proposed, boxOpened(HOME)]
// The two places main runs, each with its CYFR opened there.
const PLACES = [["the app", "", open], ["the box's screen", BOX, boxOpen]]

test("cyfr's ready shows the chooser; a second ready, or another first page, ends cyfr", () => {
  assert.deepEqual(run([ready]).s.name, "chooser")
  assert.ok(run([ready]).kinds.includes("chooser"))
  assert.equal(run([ready, ready]).s.name, "ended")
  assert.equal(run([{type: "ready", url: "https://evil.example/"}]).s.name, "ended")
})

// The rail with nobody signed in: its foot, loaded with no token.
const SIGNED_OUT_RAIL = "http://127.0.0.1:7340/rail/#read=" + READS

test("a ready with no rail says nobody is signed in: the sign-in shows, with the rail's foot under it, which reads nothing, and opens no CYFR; on the box's screen it ends cyfr", () => {
  const {s, effects} = run([signInReady])
  assert.deepEqual([s.name, s.signedIn, s.listed], ["chooser", false, false])
  assert.deepEqual(effects, [{say: "ready"}, {rail: {url: SIGNED_OUT_RAIL}}, {signin: true}])
  for (const e of [home(), openedAt(HOME)]) {
    const r = step(s, e)
    assert.deepEqual([r.state.name, r.state.home, r.do], ["chooser", "", []], `${e.type}, from before the account signed out`)
  }
  assert.equal(run([signInReady], BOX).s.name, "ended")
})

test("signed-in shows the rail and the chooser, the passkey's page closed; before ready, with another address, or on the box's screen it ends cyfr", () => {
  const {s, effects} = run([signInReady, signedIn])
  assert.deepEqual([s.name, s.signedIn], ["chooser", true])
  assert.deepEqual(effects.slice(-5), [{say: "signed in"}, {unaccount: true}, {close: true}, {rail: {url: RAIL + READS}}, {chooser: []}])
  assert.equal(run([signedIn]).s.name, "ended", "before ready")
  for (const rail of [undefined, "https://evil.example/rail/#read=cmVhZA", "http://127.0.0.1:7340/bootstrap/#read=cmVhZA", "http://127.0.0.1:7340/rail/#read="]) {
    assert.equal(run([signInReady, {type: "signed-in", message: {type: "signed-in", rail}}]).s.name, "ended", String(rail))
  }
  assert.equal(run([ready, signedIn], BOX).s.name, "ended", "on the box's screen")
})

test("signed-out closes everything of the account's, from any state, and the sign-in shows with the rail's foot under it; what was on the way then does nothing", () => {
  const from = {"the chooser": [ready], "a proposal": proposed, "a CYFR open": open, "a departure": [...open, selects(BOB)],
    "a lock": [...open, locked()], "the passkey's page": [signInReady, opening()], "the list shown": [ready, listed]}
  for (const [name, events] of Object.entries(from)) {
    const {s, effects, kinds} = run([...events, signedOut])
    assert.deepEqual(effects.slice(kinds.lastIndexOf("say")), [{say: "signed out"}, {unaccount: true}, {close: true},
      ...(name === "the list shown" ? [{listed: false}] : []), {rail: {url: SIGNED_OUT_RAIL}}, {signin: true}], name)
    assert.deepEqual([s.name, s.signedIn, s.listed, s.home, s.opening, s.railURL], ["chooser", false, false, "", null, ""], name)
    for (const late of [leftOf(1), parted(1), {type: "late", id: 1}, forgot, home(BOB, 9), openedAt(HOME), accountFailed,
      {type: "rename-chosen", home: BOB}, {type: "sign-out-chosen"}]) {
      const r = step(s, late)
      assert.deepEqual([r.state.name, r.state.home, r.do], ["chooser", "", []], `${name}: ${late.type}`)
    }
  }
  assert.equal(run([signedOut]).s.name, "ended", "before ready")
  assert.equal(run([ready, signedOut], BOX).s.name, "ended", "on the box's screen")
})

test("a proposal is answered home-ready and replaced by the next until cyfr says it opened", () => {
  const {s, effects} = run(proposed)
  assert.equal(s.name, "proposed")
  assert.deepEqual(effects.at(-1), {send: {type: "home-ready", fields: {home: HOME, attempt: 1}}})
  assert.equal(run([...proposed, home("https://bob.example", 2)]).s.home, "https://bob.example", "after a failure")
  assert.equal(run(open).s.name, "open")
  assert.equal(run([...open, home("https://bob.example", 2)]).s.name, "ended", "a proposal after a commit")
  assert.equal(run([...proposed, openedAt("https://bob.example")]).s.name, "ended")
  assert.equal(run([...proposed, openedAt(HOME, 2)]).s.name, "ended", "an opened of another attempt")
  assert.equal(run([ready, openedAt(HOME)]).s.name, "ended", "opened with nothing proposed")
})

test("nothing loads and no window opens before ready", () => {
  const s = initial()
  for (const e of [{type: "navigate", window: "content", url: READY, target: "top", asker: "top", showing: ""},
    {type: "account-navigate", url: OPENED, target: "top"}]) {
    assert.equal(step(s, e).allow, false, e.type)
  }
  assert.equal(step(s, {type: "open-window", url: "http://127.0.0.1:7340/confirm?ref=c"}).open, "deny")
})

test("the computer's lock and sleep are no events of main's, which locks for neither", () => {
  for (const [where, screen, opened] of PLACES) {
    for (const before of [[ready], proposed, opened]) {
      for (const type of ["lock", "lock-screen", "suspend"]) {
        assert.deepEqual(run([...before, {type, why: type}], screen), run(before, screen), `${where}: ${type}`)
      }
    }
  }
})

test("main's own lock, on the box's screen, closes the content first, then tells cyfr, waits for its locked and forgets nothing", () => {
  const locking = run([...boxOpen, lost], BOX)
  assert.equal(locking.s.name, "locking")
  const at = locking.kinds.lastIndexOf("say")
  assert.equal(locking.effects[at].say, "locked: the page was lost")
  assert.deepEqual(locking.effects.slice(at + 1), [{close: true}, {unupdate: true}, {send: {type: "lock"}}])
  assert.equal(step(locking.s, given).allow, false, "nothing loads while locking")
  assert.deepEqual(run([...boxOpen, lost, forgot], BOX).s.name, "locking", "only cyfr's locked ends it")
  const past = run([...boxOpen, lost, locked(HOME)], BOX)
  assert.equal(past.s.name, "open")
  assert.ok("chooser" in past.effects.at(-1))
  assert.ok(!past.kinds.includes("forget"))
})

test("cyfr's own locked is the device's session ending: forgotten, with nothing sent back, before the chooser shows", () => {
  for (const [where, screen, opened] of PLACES) {
    for (const before of [[ready], proposed, opened]) {
      const locking = run([...before, locked(HOME)], screen)
      assert.equal(locking.s.name, "locking", where)
      assert.deepEqual(locking.effects.slice(locking.kinds.lastIndexOf("say")), [{say: "locked: the device locked"}, {close: true},
        ...(screen ? [{unupdate: true}] : []), {forget: true}], where)
      assert.equal(run([...before, locked(HOME), locked(HOME)], screen).s.name, "locking", "the chooser waits for what is forgotten")
      assert.deepEqual(run([...before, locked(HOME), forgot], screen).effects.at(-1), {chooser: []}, where)
    }
    assert.equal(run([...opened, locked(HOME), forgot], screen).s.name, "open", where)
    assert.equal(run([...opened, locked(), forgot], screen).s.name, "chooser", `${where}: a locked naming none`)
  }
})

test("the lock is a barrier: what cyfr sent before its locked is dropped, and its locked says what main keeps to", () => {
  // What was on the pipe before cyfr read main's lock is dropped: cyfr
  // runs on and main keeps to what it committed.
  const committed = run([...boxOpen, lost, home("https://bob.example", 2), boxOpened(HOME), locked(HOME)], BOX)
  assert.equal(committed.s.name, "open")
  assert.equal(committed.s.home, HOME)
  assert.ok(!committed.kinds.includes("end"))
  assert.deepEqual(committed.effects.at(-1), {chooser: []})
  const cancelled = run([...proposed, locked(), home(), openedAt(HOME), forgot])
  assert.equal(cancelled.s.name, "chooser")
  assert.equal(cancelled.s.home, "")
  const other = run([...boxOpen, lost, locked("https://bob.example")], BOX)
  assert.equal(other.s.name, "chooser", "a locked naming another CYFR")
  const own = run([ready, locked(HOME), forgot])
  assert.equal(own.s.name, "chooser", "cyfr's own locked naming a CYFR main never kept to")
  assert.equal(own.s.home, "")
  assert.equal(run([...proposed, locked(), forgot, home(HOME, 2)]).s.name, "proposed", "the next proposal after the lock")
})

test("in the app a page of the CYFR sent to its sign-in page is left, and comes back through the chooser, which opens that CYFR again", () => {
  for (const [name, over] of [
    ["the CYFR ending the session, by its redirect", {}],
    ["one of the CYFR's pages going there", {url: HOME + "/login", redirect: false}]]) {
    const at = {...toSignIn, ...over}
    const r = step(run(open).s, at)
    assert.equal(r.allow, false, name)
    assert.deepEqual(r.do, [{say: "left: the CYFR ended its pages' session"}, {close: true}, {part: {id: 1}},
      {send: {type: "leave", fields: {id: 1}}}, {deadline: {id: 1}}], name)
    const back = run([...open, at, parted(1), leftOf(1)])
    assert.deepEqual([back.s.name, back.s.home], ["chooser", ""], name)
    assert.deepEqual(back.effects.at(-1), {chooser: [], connect: HOME}, name)
  }
})

test("the sign-in page's own loads, the ticket's page's, and the box's screen's are never sent to sign in", () => {
  const login = HOME + "/login"
  for (const [name, screen, over, allow] of [
    ["the chooser loading the sign-in page", "", {url: login, showing: "http://127.0.0.1:7340/bootstrap/", redirect: false}, false],
    ["the sign-in page loading itself", "", {url: login, showing: login, redirect: false}, true],
    ["the sign-in page's redirect to itself", "", {url: login + "?error=refused", showing: login}, true],
    ["the page the app's ticket was spent on, where another would end the same way", "", {showing: HOME + SIGNED}, true],
    ["main's own load of the ticket's page, which the CYFR sends there", "", {asker: "none", showing: HOME + SIGNED}, true],
    ["the box's screen", BOX, {}, true],
    ["a page that is not the sign-in", "", {url: HOME + "/login/else"}, true],
    ["a frame's load", "", {target: "frame", asker: "frame-inside"}],
    ["a frame asking the top frame", "", {asker: "frame-outside"}, false],
    ["a confirmation window", "", {window: "child"}]]) {
    const r = step(run(screen ? boxOpen : open, screen).s, {...toSignIn, ...over, by: over.showing ?? toSignIn.by})
    assert.equal(r.state.name, "open", name)
    assert.ok(!r.do.some((e) => e.close || e.send), name)
    if (allow !== undefined) assert.equal(r.allow, allow, name)
  }
})

test("main answers a proposal home-ready at once and keeps to a CYFR only once cyfr opened it, in the app and on the box's screen", () => {
  for (const [where, screen, opened] of PLACES) {
    const waiting = run([ready, home()], screen)
    assert.deepEqual(waiting.effects.at(-1), {send: {type: "home-ready", fields: {home: HOME, attempt: 1}}}, where)
    assert.ok(!waiting.effects.some((e) => e.page || e.forget), `${where}: nothing opened or cleared for a proposal`)
    for (const url of [HOME + "/", HOME + "/login", HOME + "/auth/device/complete/x"]) {
      assert.equal(step(waiting.s, navigate({url})).allow, false, `${where}: ${url}`)
    }
    assert.deepEqual(step(waiting.s, toSignIn), {state: waiting.s, allow: false, do: []}, `${where}: nor a page sent to sign in, which leaves nothing`)
    assert.equal(step(waiting.s, navigate({url: HOME + "/", target: "frame", asker: "frame-inside"})).allow, false, `${where}: nor a frame`)
    assert.equal(step(step(waiting.s, opened.at(-1)).state, given).allow, true, where)
  }
})

test("each proposal is answered as it comes, and only the last one's opened opens", () => {
  const bob = "https://bob.example"
  const over = run([ready, home(HOME, 1), home(bob, 2), home(HOME, 3)])
  assert.deepEqual(over.effects.filter((e) => e.send?.type === "home-ready").map((e) => e.send.fields.attempt), [1, 2, 3])
  assert.equal(step(over.s, openedAt(HOME, 1)).state.name, "ended", "an opened of an earlier proposal")
  assert.equal(step(over.s, openedAt(HOME, 3)).state.name, "open")
})

test("main alone loads the page cyfr names of a CYFR committed, in the app, and the notices are told by then; on the box's screen it loads none", () => {
  assert.deepEqual(run(open).effects.at(-1), {page: {url: HOME + SIGNED}})
  for (const url of [undefined, "https://bob.example" + SIGNED, "http://127.0.0.1:7340/", HOME + ":8443/", "not an address"]) {
    const bad = run([...proposed, {type: "opened", home: HOME, url, message: {type: "opened", home: HOME, attempt: 1}}])
    assert.equal(bad.s.name, "ended", `a page that is none of that CYFR's: ${url}`)
    assert.ok(!bad.kinds.includes("page"), String(url))
  }
  const onBox = run(boxOpen, BOX)
  assert.equal(onBox.s.name, "open")
  assert.ok(!onBox.kinds.includes("page"), "the chooser there goes on to the device's pages")
  assert.equal(run([...proposed, openedAt(HOME)], BOX).s.name, "ended", "a page named on the box's screen")
  assert.deepEqual(run(unleft).s.notices, ["unleft"])
  assert.deepEqual(run([...unleft, home(), openedAt(HOME)]).s.notices, [])
})

const atWays = "http://127.0.0.1:7340/bootstrap/#on=app"
// The sign-in's first page, at cyfr's own address.
const SIGN_IN_PAGE = "http://127.0.0.1:7340/"
const BOB = "https://bob.example:8443"
const RAIL_DOC = "http://127.0.0.1:7340/rail/"
// A press on the rail: a navigation of its page to `path`, which main
// answers.
const railed = (path, over = {}) => ({type: "navigate", window: "rail", url: "http://127.0.0.1:7340" + path, target: "top",
  asker: "top", showing: RAIL_DOC, by: RAIL_DOC, ...over})
const selects = (h) => railed("/rail/select?cyfr=" + encodeURIComponent(h))
const named = (h, name) => railed("/rail/name?cyfr=" + encodeURIComponent(h) + "&name=" + encodeURIComponent(name))
const UPDATE_DOC = "http://127.0.0.1:7340/update/"
// A press on the update's card: a navigation of its page to `path`, which main
// answers.
const updated = (path, over = {}) => ({type: "navigate", window: "update", url: "http://127.0.0.1:7340" + path, target: "top",
  asker: "top", showing: UPDATE_DOC, by: UPDATE_DOC, ...over})
const parted = (id) => ({type: "parted", id})
// A departure cyfr did not answer in time, and the fresh cyfr ready: the
// chooser keeps the notice of it (unleft).
const late = {type: "late", id: 1}
const unleft = [...open, selects(BOB), late, ready]
const boxUnleft = [...boxOpen, selects(BOB), late, ready]

// The passkey's page, as cyfr has it opened and as its page ends
// (tests/fixtures/app_sign_in.json).
const SIGN_IN = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/app_sign_in.json", import.meta.url)))
const FRAGMENT = SIGN_IN.opens[1].fragment
const OPENED = `${ACCOUNT}/account/add#${FRAGMENT}`
const opening = (url = OPENED, id = 1) => ({type: "account", message: {type: "account", id, url}})
const accountNavigate = (url, target = "top") => ({type: "account-navigate", url, target})
const accountStarted = (url) => ({type: "account-started", url})
const accountLanded = (url) => ({type: "account-landed", url})
const accountFailed = {type: "account-failed"}
const failedOf = (id) => [{unaccount: true}, {send: {type: "account-failed", fields: {id}}}]

test("a press on the rail for another CYFR leaves the one open, and the chooser connects to it once both left and parted", () => {
  for (const [where, screen, opened] of PLACES) {
    const leaving = run([...opened, selects(BOB)], screen)
    assert.equal(leaving.s.name, "locking", where)
    assert.deepEqual(leaving.effects.slice(-4), [{close: true}, {part: {id: 1}}, {send: {type: "leave", fields: {id: 1}}},
      {deadline: {id: 1}}], where)
    assert.ok(!leaving.kinds.includes("forget"), "nothing of the CYFR left is forgotten")
    assert.equal(run([...opened, selects(BOB), leftOf(1)], screen).s.name, "locking", "left alone")
    assert.equal(run([...opened, selects(BOB), parted(1)], screen).s.name, "locking", "parted alone")
    for (const order of [[leftOf(1), parted(1)], [parted(1), leftOf(1)]]) {
      const done = run([...opened, selects(BOB), ...order], screen)
      assert.equal(done.s.name, "chooser", where)
      assert.equal(done.s.home, "", "main keeps to none")
      assert.deepEqual(done.effects.at(-1), {chooser: [], connect: BOB}, where)
    }
  }
  const at = run([ready, selects(BOB)])
  assert.deepEqual(at.effects.slice(-2), [{close: true}, {chooser: [], connect: BOB}], "from the chooser, at once")
  assert.ok(!at.effects.some((e) => e.send), "with nothing to leave")
  assert.deepEqual(step(run(open).s, selects(HOME)).do, [{show: true}], "the CYFR open is shown")
})

test("a departure ends at its own left and parted alone, and the next is numbered after it", () => {
  const waiting = [...open, selects(BOB), parted(1)]
  for (const [what, events] of Object.entries({
    "a locked": [parted(1), locked()],
    "an unasked locked naming the CYFR": [parted(1), locked(HOME)],
    "a left of another id": [parted(1), leftOf(2)],
    "a left of none": [parted(1), {type: "left", message: {type: "left"}}],
    "a parted of another id": [leftOf(1), parted(2)],
  })) {
    assert.equal(run([...open, selects(BOB), ...events]).s.name, "locking", what)
  }
  assert.equal(run([...waiting, leftOf(1), leftOf(1)]).s.name, "chooser", "a duplicate left does nothing")
  assert.equal(run([...open, leftOf(1)]).s.name, "open", "a left with no departure does nothing")
  const second = run([...waiting, leftOf(1), home(HOME, 2), openedAt(HOME, 2), selects(BOB)])
  assert.deepEqual(second.effects.filter((e) => e.send?.type === "leave").at(-1), {send: {type: "leave", fields: {id: 2}}})
  assert.equal(run([...waiting, leftOf(1), home(HOME, 2), openedAt(HOME, 2), selects(BOB), parted(2), leftOf(1)]).s.name,
    "locking", "the first departure's left, late, ends no second")
})

test("a departure past its deadline ends cyfr and starts a fresh one, which opens nothing by itself", () => {
  const late = run([...open, selects(BOB), parted(1), {type: "late", id: 1}])
  assert.equal(late.s.name, "starting")
  assert.deepEqual(late.effects.at(-1), {restart: true})
  assert.deepEqual(late.s.notices, ["unleft"])
  const fresh = run([...open, selects(BOB), {type: "late", id: 1}, ready])
  assert.deepEqual(fresh.effects.slice(-2), [{rail: {url: RAIL + READS}}, {chooser: ["unleft"]}], "the chooser says why, and resumes none")
  assert.ok(!fresh.effects.some((e) => e.connect), "the CYFR pressed is not opened")
  // With the list shown before it, the fresh cyfr, which asks for the key
  // again, has no list: the foot is under the sign-in, and no + beside it.
  const locked = run([ready, {type: "listed", message: {type: "listed"}}, ...open.slice(1), selects(BOB), {type: "late", id: 1}, signInReady])
  assert.deepEqual(locked.effects.slice(-4), [{say: "ready"}, {listed: false}, {rail: {url: SIGNED_OUT_RAIL}}, {signin: true}])
  assert.equal(locked.s.listed, false)
  for (const [what, events] of Object.entries({
    "a deadline of another id": [selects(BOB), {type: "late", id: 2}],
    "a deadline after the departure ended": [selects(BOB), parted(1), leftOf(1), {type: "late", id: 1}],
  })) {
    assert.ok(!run([...open, ...events]).kinds.includes("restart"), what)
  }
})

test("Forget is a row's menu, which main draws; confirmed, the CYFR open is left first and only then forgotten", () => {
  const menu = railed("/rail/menu?cyfr=" + encodeURIComponent(BOB) + "&name=Bob")
  assert.deepEqual(step(run(open).s, menu).do, [{menu: {home: BOB, name: "Bob"}}])
  assert.deepEqual(step(run(open).s, menu).state, run(open).s, "the menu changes nothing")
  const other = step(run(open).s, {type: "forget-confirmed", home: BOB})
  assert.deepEqual(other.do, [{send: {type: "forget", fields: {home: BOB}}}], "another CYFR, at once")
  assert.equal(other.state.name, "open")
  const own = run([...open, {type: "forget-confirmed", home: HOME}])
  assert.equal(own.s.name, "locking")
  assert.ok(!own.effects.some((e) => e.send?.type === "forget"), "nothing forgotten before it is left")
  const done = run([...open, {type: "forget-confirmed", home: HOME}, parted(1), leftOf(1)])
  assert.deepEqual(done.effects.slice(-2), [{send: {type: "forget", fields: {home: HOME}}}, {chooser: []}])
  for (const before of [[...open, selects(BOB)]]) {
    assert.deepEqual(step(run(before).s, {type: "forget-confirmed", home: BOB}).do, [], "not while a departure waits")
  }
  // On the box's screen the CYFR open is forgotten from This box, never
  // from its own row: nothing is left and nothing sent; another is as on a
  // desktop.
  const onBox = run(boxOpen, BOX).s
  assert.deepEqual(step(onBox, {type: "forget-confirmed", home: HOME}), {state: onBox, do: []}, "the CYFR open, on the box")
  assert.deepEqual(step(onBox, {type: "forget-confirmed", home: BOB}).do, [{send: {type: "forget", fields: {home: BOB}}}], "another, on the box")
})

// A press on the rail that goes somewhere, while a departure runs, is
// where that departure goes once it ends, and sends no second leave: the
// last press wins. A lock that is no departure takes none.
test("presses on the rail while a departure runs: the last is where it goes, with one leave", () => {
  const CAROL = "https://carol.example"
  const leaving = run([...open, selects(BOB)]).s
  const plus = step(leaving, railed("/rail/connect"))
  assert.deepEqual([plus.state.name, plus.allow, plus.do, plus.state.then], ["locking", false, [], {way: "add"}])
  const done = run([...open, selects(BOB), railed("/rail/connect"), selects(CAROL), parted(1), leftOf(1)])
  assert.equal(done.effects.filter((e) => e.send?.type === "leave").length, 1, "one leave")
  assert.deepEqual([done.s.name, done.effects.at(-1)], ["chooser", {chooser: [], connect: CAROL}])
  const locking = run([...open, locked()]).s
  assert.deepEqual([step(locking, selects(BOB)).do, step(locking, selects(BOB)).state], [[], locking], "a lock takes none")
  assert.deepEqual(step(leaving, railed("/rail/update?step=app")).do, [], "an update waits for the departure's end")
})

// A Connect cyfr never commits, refused, leaves main at its proposal: the
// rail takes every press there, each leaving the proposal as one leaves a
// CYFR open, so a CYFR that refuses can be pressed, added to or forgotten.
test("at a proposal cyfr never committed, a Connect refused, the rail takes every press, which leaves it as a CYFR open is left", () => {
  const at = run(proposed).s
  const plus = step(at, railed("/rail/connect"))
  assert.deepEqual([plus.state.name, plus.allow, plus.do.find((e) => e.send)], ["locking", false, {send: {type: "leave", fields: {id: 1}}}])
  const added = run([...proposed, railed("/rail/connect"), parted(1), leftOf(1)])
  assert.deepEqual([added.s.name, added.effects.at(-1)], ["chooser", {chooser: [], way: "add"}])
  const selected = run([...proposed, selects(BOB), parted(1), leftOf(1)])
  assert.deepEqual([selected.s.name, selected.effects.at(-1)], ["chooser", {chooser: [], connect: BOB}])
  const menu = railed("/rail/menu?cyfr=" + encodeURIComponent(HOME) + "&name=CYFR")
  assert.deepEqual(step(at, menu).do, [{menu: {home: HOME, name: "CYFR"}}], "its row's menu")
  const forgot = run([...proposed, {type: "forget-confirmed", home: HOME}, parted(1), leftOf(1)])
  assert.ok(!run([...proposed, {type: "forget-confirmed", home: HOME}]).effects.some((e) => e.send?.type === "forget"), "left before forgotten")
  assert.deepEqual(forgot.effects.slice(-2), [{send: {type: "forget", fields: {home: HOME}}}, {chooser: []}])
  assert.deepEqual(step(at, {type: "forget-confirmed", home: BOB}).do, [{send: {type: "forget", fields: {home: BOB}}}], "another, at once")
  assert.deepEqual(step(at, railed("/rail/update?step=app")).do, [pressedStep("app")], "Update app")
})

test("Rename has the rail's row take a name, and the name given goes to cyfr; nothing of it with nobody signed in", () => {
  for (const [where, screen, opened] of PLACES) {
    const s = run(opened, screen).s
    assert.deepEqual(step(s, {type: "rename-chosen", home: BOB}), {state: s, do: [{rename: {home: BOB}}]}, where)
    assert.deepEqual(step(s, named(BOB, "Bob's office")), {state: s, allow: false, do: [{send: {type: "name", fields: {home: BOB, name: "Bob's office"}}}]}, where)
    for (const bad of [named(BOB, ""), named(BOB, " Bob"), named(BOB, "x".repeat(41)), named(BOB, "a\nb"), named("nonsense", "Bob"),
      railed("/rail/name?cyfr=" + encodeURIComponent(BOB)), railed("/rail/name?name=Bob&cyfr=" + encodeURIComponent(BOB))]) {
      assert.deepEqual(step(s, bad), {state: s, allow: false, do: []}, `${where}: ${bad.url}`)
    }
  }
  const out = run([signInReady]).s
  assert.deepEqual(step(out, {type: "rename-chosen", home: BOB}), {state: out, do: []})
})

// The person at the list's foot: a menu main draws, named as the rail names
// them, whose Check for updates and Sign out cyfr is told;
// the foot's Sign out is told at once. With nobody signed in, and on the
// box's screen, none of it does anything.
test("the person at the list's foot opens their menu, whose Check for updates and Sign out act, and the foot's Sign out is told; with nobody signed in, and on the box's screen, none does", () => {
  const account = railed("/rail/account?name=" + encodeURIComponent("@ada"))
  for (const before of [[ready], open]) {
    const s = run(before).s
    assert.deepEqual(step(s, account), {state: s, allow: false, do: [{"account-menu": {name: "@ada"}}]}, "the menu changes nothing")
    assert.deepEqual(step(s, {type: "check-chosen"}), {state: s, do: [pressedStep("check")]}, "its Check for updates")
    assert.deepEqual(step(s, {type: "sign-out-chosen"}), {state: s, do: [{send: {type: "sign-out"}}]}, "and Sign out is cyfr's to do")
    assert.deepEqual(step(s, railed("/rail/signout")), {state: s, allow: false, do: [{send: {type: "sign-out"}}]}, "the foot's Sign out")
    for (const bad of [railed("/rail/account"), railed("/rail/account?name="), railed("/rail/account?name=%40ada&x=1"), railed("/rail/signout?x=1")]) {
      assert.deepEqual(step(s, bad), {state: s, allow: false, do: []}, bad.url)
    }
  }
  for (const [where, s] of [["nobody signed in", run([signInReady]).s], ["the box's screen", run(boxOpen, BOX).s]]) {
    for (const e of [account, railed("/rail/signout"), {type: "sign-out-chosen"}]) {
      assert.deepEqual(step(s, e), {state: s, ...(e.url ? {allow: false} : {}), do: []}, `${where}: ${e.type} ${e.url ?? ""}`)
    }
  }
  const box = run(boxOpen, BOX).s
  assert.deepEqual(step(box, {type: "check-chosen"}), {state: box, do: []}, "no person's menu on the box's screen")
})

// The rail is the list at the window's left while the account's list holds a
// CYFR, and the foot under the page while it holds none, as cyfr tells it
// (listed, unlisted): told once each time it changes, whatever main shows.
// The box's screen always shows the list.
test("the rail is the list while the account's list holds a CYFR and the foot while it holds none, as cyfr tells it", () => {
  const unlisted = {type: "unlisted", message: {type: "unlisted"}}
  const shown = run([ready, listed])
  assert.deepEqual([shown.s.listed, shown.effects.at(-1)], [true, {listed: true}])
  assert.deepEqual(step(shown.s, listed).do, [], "once")
  const gone = step(shown.s, unlisted)
  assert.deepEqual([gone.state.listed, gone.do], [false, [{listed: false}]])
  for (const events of [open, [...open, selects(BOB)], [...open, locked()], [signInReady, opening()]]) {
    const r = step(run(events).s, listed)
    assert.deepEqual(r.do, [{listed: true}], "whatever main shows")
    assert.deepEqual({...r.state, listed: false}, run(events).s, "and nothing else changes")
  }
  assert.deepEqual(step(run(boxOpen, BOX).s, listed).do, [], "the box's screen")
})

test("the rail's page loads nothing, and only its own top frame's presses act", () => {
  const s = run(open).s
  for (const [what, e] of Object.entries({
    "an address that is no press": railed("/"),
    "a press with more": railed("/rail/select?cyfr=" + encodeURIComponent(BOB) + "&x=1"),
    "a press of no CYFR's origin": railed("/rail/select?cyfr=" + encodeURIComponent(BOB + "/")),
    "the CYFR's page": railed("", {url: HOME + "/"}),
    "a redirect": {...selects(BOB), redirect: true},
    "a frame": {...selects(BOB), target: "frame", asker: "frame-inside"},
    "another document": {...selects(BOB), by: CHOOSER_DOC},
    "the content window": {...selects(BOB), window: "content"},
  })) {
    const r = step(s, e)
    assert.equal(r.allow, false, what)
    assert.ok(!r.do.some((x) => x.send || x.close || x.menu || x.chooser), `${what}: ${JSON.stringify(r.do)}`)
  }
  for (const before of [[], [...open, selects(BOB)]]) {
    assert.deepEqual(step(run(before).s, selects(BOB)).do, [], "nothing done while cyfr starts, or a departure waits")
  }
})

// What cyfr is told of a press on an update: the step it was drawn for.
function pressedStep(name) { return {send: {type: "update-pressed", fields: {step: name}}} }

test("a press on the update's control tells cyfr the step it is drawn for, one each, and nothing here opens", () => {
  for (const before of [open, [ready], [signInReady], [ready, signedOut], [signInReady, opening()]]) {
    const s = run(before).s
    for (const name of ["app", "stack", "check"]) {
      assert.deepEqual(step(s, railed("/rail/update?step=" + name)), {state: s, allow: false, do: [pressedStep(name)]}, name)
    }
    for (const no of ["/rail/update", "/rail/update?step=", "/rail/update?step=both", "/rail/update?step=app&step=stack", "/rail/update?step=app&x=1"]) {
      assert.deepEqual(step(s, railed(no)), {state: s, allow: false, do: []}, no)
    }
    const fromPage = navigate({url: "http://127.0.0.1:7340/rail/update?step=app", showing: SIGN_IN_PAGE})
    assert.deepEqual(step(s, fromPage).do, [], "no page of the content presses it")
  }
  for (const before of [[], [...open, selects(BOB)]]) {
    assert.deepEqual(step(run(before).s, railed("/rail/update?step=app")).do, [], "not while cyfr starts or a departure waits")
  }
})

test("the update's card shows and goes as cyfr says, whatever main shows, and a ready shows none by itself", () => {
  const shown = {type: "update-shown", message: {type: "update-shown"}}, hidden = {type: "update-hidden", message: {type: "update-hidden"}}
  for (const [events, screen] of [[open], [[ready]], [[signInReady]], [[...open, selects(BOB)]], [boxOpen, BOX]]) {
    const r = run(events, screen)
    assert.ok(!r.effects.some((e) => e.update), "none by itself")
    assert.deepEqual(step(r.s, shown), {state: r.s, do: [{say: "an update's card shows"}, {update: {url: UPDATE}}]})
    assert.deepEqual(step(r.s, hidden), {state: r.s, do: [{unupdate: true}]})
  }
  const noUpdate = {type: "ready", url: READY, message: {type: "ready", url: READY, rail: RAIL}}
  for (const screen of ["", BOX]) assert.equal(step(initial(screen), noUpdate).state.name, "ended", "a ready naming no card ends cyfr")
})

test("the update's card loads nothing; its yes names its question, its Try again a step, and its close is told to cyfr, from its own top frame alone", () => {
  const s = run(open).s
  for (const [what, e] of Object.entries({
    "an address that is no press": updated("/update/"),
    "a yes naming no question": updated("/update/start"),
    "a yes naming question 0": updated("/update/start?offer=0"),
    "a yes with more": updated("/update/start?offer=4&target=9.9.9"),
    "a yes naming its question twice": updated("/update/start?offer=4&offer=5"),
    "a yes past a safe number": updated("/update/start?offer=99999999999999999"),
    "a Try again of no step": updated("/update/press?step=both"),
    "a height that is none": updated("/update/size?height=0&at=control&keys=1"),
    "the read": updated("/update/read"),
    "a redirect": {...updated("/update/start?offer=4"), redirect: true},
    "a frame": {...updated("/update/start?offer=4"), target: "frame", asker: "frame-inside"},
    "the rail's document": {...updated("/update/start?offer=4"), by: RAIL_DOC},
    "the rail's window": {...updated("/update/start?offer=4"), window: "rail"},
    "the content window": {...updated("/update/start?offer=4"), window: "content", by: UPDATE_DOC},
    "a CYFR's page": {...updated("/update/start?offer=4"), window: "content", by: HOME + "/", showing: HOME + "/"},
  })) {
    const r = step(s, e)
    assert.equal(r.allow, false, what)
    assert.ok(!r.do.some((x) => x.send || x.update || x.unupdate || x.sized), `${what}: ${JSON.stringify(r.do)}`)
  }
  for (const before of [open, [ready], [signInReady]]) {
    const at = run(before).s
    assert.deepEqual(step(at, updated("/update/start?offer=4")).do, [{send: {type: "update", fields: {offer: 4}}}])
    assert.deepEqual(step(at, updated("/update/press?step=stack")).do, [pressedStep("stack")])
    assert.deepEqual(step(at, updated("/update/close")).do, [{send: {type: "update-closed"}}])
    assert.deepEqual(step(at, updated("/update/size?height=140&at=person&keys=1")).do, [{sized: {height: 140, at: "person", keys: true}}])
  }
  for (const before of [[], [...open, selects(BOB)]]) {
    assert.deepEqual(step(run(before).s, updated("/update/start?offer=4")).do, [], "not while cyfr starts or a departure runs")
  }
})

test("in the app a lost page is shown again, a lost confirmation is closed alone, and neither locks", () => {
  for (const before of [[signInReady], [ready], open]) {
    const s = run(before).s
    assert.deepEqual(step(s, {type: "lost"}), {state: s, do: [{reload: true}]})
    assert.deepEqual(step(s, {type: "lost", window: "child"}), {state: s, do: []})
  }
})

test("cyfr's loss ends main from any state, closing first, and signs nobody out", () => {
  for (const before of [[], [ready], proposed, open, [...open, toSignIn], [signInReady, opening()]]) {
    const {s, kinds} = run([...before, {type: "gone", why: "it exited (1)"}])
    assert.equal(s.name, "ended")
    assert.deepEqual(kinds.slice(-3), ["unaccount", "close", "end"])
    assert.ok(!kinds.includes("forget"))
  }
  assert.deepEqual(run([...open, {type: "gone", why: "x"}, toSignIn, ready, locked(HOME), signedIn, signedOut, opening()]).kinds.slice(-2), ["close", "end"],
    "nothing more once ended, a lock neither")
  assert.deepEqual(run([...open, {type: "gone", why: "x"}, {type: "quit"}]).effects.at(-1), {quit: true}, "but quitting, which goes")
})

test("the screen shell's ending closes at once and quits, settling no lock, so nothing opens after it", () => {
  const screen = (events) => run(events, BOX)
  const LOCAL = "http://h-xeypbemm44chehc5.localhost:4000"
  const mine = (attempt) => home(LOCAL, attempt)
  const shown = [ready, mine(1), boxOpened(LOCAL)]
  const ending = {type: "ending", message: {type: "ending"}}
  for (const [name, before] of Object.entries({"open": shown, "locking, the forget still running": [...shown, locked()],
    "locking, a later proposal heard": [...shown, locked(), mine(2)], "proposed": [ready, mine(1)], "at the chooser": [ready]})) {
    const {s, effects} = screen([...before, ending])
    const last = effects.slice(-2)
    assert.equal(s.name, "ended", name)
    assert.deepEqual(last, [{close: true}, {say: "cyfr ended: the screen shell is ending", quit: true}], name)
    const after = screen([...before, ending, forgot, mine(3), locked(), {type: "gone", why: "it exited (0)"}])
    assert.deepEqual(after.effects.slice(effects.length), [], `${name}: nothing after the ending`)
  }
})

test("quitting closes and quits, from any state, and signs nobody out", () => {
  for (const before of [[ready], proposed, open, [...open, toSignIn]]) {
    const {kinds} = run([...before, {type: "quit"}])
    assert.deepEqual(kinds.slice(-2), ["close", "quit"])
    assert.ok(!kinds.includes("forget"))
  }
})

const failed = (over) => ({type: "load-failed", code: -106, url: HOME + "/threads", ...over})

test("on the box's screen a CYFR's page whose load failed shows the chooser saying so, and locks, closes and forgets nothing", () => {
  for (const code of [-21, -106, -202, -324, -379]) {
    const before = {...run(boxOpen, BOX).s, notices: ["unleft"]}
    const r = step(before, failed({code}))
    assert.deepEqual(r.do, [{say: `unanswered: the CYFR's page did not load (${code})`}, {back: ["unleft", `unanswered ${HOME}`]}])
    assert.deepEqual(r.state, before, "nothing of main's changes")
  }
})

test("in the app a CYFR's page whose load failed is left, and the chooser then connects to that CYFR again, forgetting nothing", () => {
  for (const code of [-21, -106, -202, -324, -379]) {
    const leaving = run([...open, failed({code})])
    assert.equal(leaving.s.name, "locking")
    assert.deepEqual(leaving.effects.slice(-5), [{say: `left: the CYFR's page did not load (${code})`}, {close: true}, {part: {id: 1}},
      {send: {type: "leave", fields: {id: 1}}}, {deadline: {id: 1}}])
    const back = run([...open, failed({code}), leftOf(1), parted(1)])
    assert.deepEqual([back.s.name, back.s.home], ["chooser", ""])
    assert.deepEqual(back.effects.at(-1), {chooser: [], connect: HOME}, "which tries it until it answers")
    assert.ok(!back.kinds.includes("forget"))
  }
})

test("a load given up, one elsewhere and one with no CYFR open are no failure of the CYFR's", () => {
  const cases = {
    "given up": [open, failed({code: -3})],
    "the chooser's own": [open, failed({url: "http://127.0.0.1:7340/bootstrap/"})],
    "the account service's": [open, failed({url: ACCOUNT + "/account/sign"})],
    "another port of its host": [open, failed({url: HOME + ":9443/"})],
    "no CYFR": [[ready], failed({})],
    "nobody signed in": [[signInReady], failed({})],
    "proposed": [proposed, failed({})],
    "locking": [[...open, locked()], failed({})],
    "a departure": [[...open, toSignIn], failed({})],
    "ended": [[...open, {type: "quit"}], failed({})]
  }
  for (const [name, [events, event]] of Object.entries(cases)) {
    const s = run(events).s
    assert.deepEqual(step(s, event), {state: s, do: []}, name)
  }
})

test("a lock that follows a load's failure has nothing of it to tell", () => {
  const {effects} = run([...boxOpen, failed({}), locked(HOME), forgot], BOX)
  assert.deepEqual(effects.filter((e) => e.chooser).at(-1), {chooser: []})
})

test("the chooser loads no page of the CYFR open: in the app main alone does, and on the box's screen the device's pages give it", () => {
  // A lock that keeps to the CYFR leaves it open, and the chooser shows.
  for (const [where, screen, opened] of PLACES) {
    const {s, effects} = run([...opened, locked(HOME), forgot], screen)
    assert.equal(s.name, "open", where)
    assert.deepEqual(effects.at(-1), {chooser: []}, where)
    for (const url of [HOME + "/login", HOME + "/", HOME + SIGNED]) {
      assert.deepEqual(step(s, navigate({url, showing: CHOOSER_DOC})), {state: s, allow: false, do: []}, `${where}: ${url}`)
    }
  }
})

test("the passkey's page opens at the address cyfr named, the account service's page that takes a passkey with the app's fragment, and any other ends cyfr", () => {
  const s = run([signInReady]).s
  for (const {name, fragment} of SIGN_IN.opens) {
    const url = `${ACCOUNT}/account/add#${fragment}`
    const r = step(s, opening(url, 7))
    assert.deepEqual(r, {state: {...s, opening: {id: 7, url}}, do: [{account: {url}}]}, name)
  }
  const again = run([signInReady, opening(), opening(OPENED, 2)])
  assert.deepEqual([again.s.opening.id, again.effects.slice(-2)], [2, [{account: {url: OPENED}}, {account: {url: OPENED}}]], "another in place of the one open")
  for (const [why, url] of Object.entries({
    "the recovery page": `${ACCOUNT}/account/recover#${FRAGMENT}`,
    "plain http": OPENED.replace("https:", "http:"), "another of its pages": `${ACCOUNT}/account/sign#${FRAGMENT}`,
    "a query": `${ACCOUNT}/account/add?x=1#${FRAGMENT}`, "a user name": OPENED.replace("https://", "https://ada@"),
    "no fragment": ACCOUNT + "/account/add", "a fragment that names no attempt": `${ACCOUNT}/account/add#${SIGN_IN.refused_opens[0].fragment}`,
    "no address": "account"
  })) {
    const bad = run([signInReady, opening(url)])
    assert.equal(bad.s.name, "ended", why)
    assert.ok(!bad.kinds.includes("account"), why)
  }
})

test("an account message opens nothing while somebody is signed in, whatever it names", () => {
  for (const [name, before, screen] of [["the chooser", [ready]], ["a proposal", proposed], ["a CYFR open", open], ["a departure", [...open, selects(BOB)]],
    ["a lock", [...open, locked()]], ["signed in since", [signInReady, signedIn]], ["the box's screen", [ready], BOX]]) {
    const s = run(before, screen).s
    for (const url of [OPENED, "https://evil.example/"]) assert.deepEqual(step(s, opening(url)), {state: s, do: []}, name)
  }
})

// Every address that is not the live opening's own, for the passkey's page.
const elsewhere = {
  "its fragment at the recovery page": `${ACCOUNT}/account/recover#${FRAGMENT}`,
  "another attempt's fragment at its own page": `${ACCOUNT}/account/add#${SIGN_IN.opens[0].fragment}`,
  "its fragment with more": OPENED + "&more=1",
  "the recovery page with no fragment": ACCOUNT + "/account/recover",
  "another origin": `https://evil.example/account/add#${FRAGMENT}`,
  "another port": `${ACCOUNT}:8443/account/add#${FRAGMENT}`,
  "plain http": OPENED.replace("https:", "http:"),
  "another path": `${ACCOUNT}/account/sign#${FRAGMENT}`,
  "a path under its own": `${ACCOUNT}/account/add/x#${FRAGMENT}`,
  "a query": `${ACCOUNT}/account/add?next=x#${FRAGMENT}`,
  "a user name": OPENED.replace("https://", "https://ada@"),
  "a CYFR's page": HOME + "/",
  "the app's own page": "http://127.0.0.1:7340/",
  "no address": "nonsense"
}

test("the passkey's page loads the live opening's fragment at its page alone, and any other load is refused and ends the opening, told once, the sign-in shown in its place", () => {
  const s = run([signInReady, opening(OPENED, 4)]).s
  assert.deepEqual(step(s, accountStarted(OPENED)), {state: s, do: []})
  assert.deepEqual(step(s, accountNavigate(OPENED)), {state: s, allow: true, do: []})
  for (const end of [SIGN_IN.dones[0], SIGN_IN.nones[0]]) {
    assert.equal(step(s, accountNavigate(`${ACCOUNT}/account/add#${end.fragment}`)).allow, false, `${end.name} is no page it loads`)
  }
  for (const [why, url] of Object.entries(elsewhere)) {
    const over = {...s, opening: null}
    assert.deepEqual(step(s, accountNavigate(url)), {state: over, allow: false, do: failedOf(4)}, why)
    assert.deepEqual(step(s, accountStarted(url)), {state: over, do: failedOf(4)}, `${why}, however it began`)
    assert.deepEqual(step(over, accountStarted(url)).do, [], `${why}: told once`)
  }
  for (const url of [OPENED, ...Object.values(elsewhere)]) {
    assert.deepEqual(step(s, accountNavigate(url, "frame")), {state: s, allow: false, do: []}, `a frame loads nothing and ends nothing: ${url}`)
  }
})

test("with no opening live the passkey's page loads nothing, before ready, at the sign-in, signed in and while locking", () => {
  for (const [name, events] of Object.entries({"starting": [], "the sign-in": [signInReady], "an opening ended": [signInReady, opening(), accountFailed],
    "the chooser": [ready], "a CYFR open": open, "locking": [...open, locked()]})) {
    const s = run(events).s
    for (const url of [OPENED, HOME + "/"]) {
      assert.deepEqual(step(s, accountNavigate(url)), {state: s, allow: false, do: []}, `${name}: ${url}`)
      assert.deepEqual(step(s, accountNavigate(url, "frame")), {state: s, allow: false, do: []}, `${name}, a frame: ${url}`)
    }
  }
})

test("no page opens the passkey's page: a navigation or a new window of a CYFR's page, or of the sign-in's, to the opening's own address opens none", () => {
  const states = {"a CYFR open": run(open).s, "the chooser": run([ready]).s, "the sign-in": run([signInReady]).s,
    "the sign-in, its passkey's page open": run([signInReady, opening()]).s}
  const pages = [HOME + "/settings", "http://127.0.0.1:7340/", "http://127.0.0.1:7340/bootstrap/", ACCOUNT + "/account/add"]
  for (const [name, s] of Object.entries(states)) {
    for (const url of [OPENED, OPENED.replace("/add", "/recover")]) {
      for (const by of pages) {
        for (const over of [{}, {redirect: true}, {asker: "none", by: ""}, {asker: "frame-inside"}, {target: "frame", asker: "frame-inside"}, {window: "child"}]) {
          assert.deepEqual(step(s, navigate({url, showing: by, ...over})), {state: s, allow: false, do: []}, `${name}: from ${by}, ${JSON.stringify(over)}`)
        }
        const r = step(s, {type: "open-window", url, by})
        assert.deepEqual([r.state, r.open], [s, "deny"], `${name}: a window of ${by}`)
        assert.ok(r.do.every((e) => e.external), `${name}: at the most the person's browser shows it: ${JSON.stringify(r.do)}`)
      }
    }
  }
})

test("the passkey's page ends at done or none, which cyfr is told whole and once, under the opening's number, and the sign-in shows in its place", () => {
  const s = run([signInReady, opening(OPENED, 5)]).s
  assert.ok(SIGN_IN.dones.length > 0 && SIGN_IN.nones.length > 0)
  for (const {name, fragment} of [...SIGN_IN.dones, ...SIGN_IN.nones]) {
    const answer = `${ACCOUNT}/account/add#${fragment}`
    assert.deepEqual(step(s, accountStarted(answer)), {state: s, do: []}, `${name}: its start says nothing`)
    const r = step(s, accountLanded(answer))
    assert.deepEqual(r, {state: {...s, opening: null}, do: [{unaccount: true}, {send: {type: "account-done", fields: {id: 5, fragment}}}]}, name)
    for (const after of [accountLanded(answer), accountStarted(answer), accountFailed]) {
      assert.deepEqual(step(r.state, after).do, [], `${name}: nothing more at ${after.type}`)
    }
  }
  const {fragment} = SIGN_IN.dones[0]
  for (const [why, url] of Object.entries({"its own address": OPENED, "another origin's": `https://evil.example/account/add#${fragment}`,
    "the recovery page's": `${ACCOUNT}/account/recover#${fragment}`, "another page's": `${ACCOUNT}/account/sign#${fragment}`,
    "one with a query": `${ACCOUNT}/account/add?x#${fragment}`, "no answer": `${ACCOUNT}/account/add#undone=1`, "none alone": `${ACCOUNT}/account/add#none`})) {
    assert.deepEqual(step(s, accountLanded(url)), {state: s, do: []}, why)
  }
})

// Each opening of the vectors, left by Escape or main's bound, whatever its
// page did or did not draw, ends at the none of its own attempt (nones).
test("a passkey's page the person left ends at the none main draws for its attempt, told once, and the sign-in shows again", () => {
  for (const {name, attempt} of SIGN_IN.nones) {
    const opened = `${ACCOUNT}/account/add#${SIGN_IN.opens[0].fragment.replace(SIGN_IN.opens[0].attempt, attempt)}`
    const s = run([signInReady, opening(opened, 6)]).s
    const fragment = SIGN_IN.nones.find((n) => n.attempt === attempt).fragment
    const r = step(s, {type: "account-left"})
    assert.deepEqual(r, {state: {...s, opening: null}, do: [{unaccount: true}, {send: {type: "account-done", fields: {id: 6, fragment}}}]}, name)
    assert.deepEqual(step(r.state, {type: "account-left"}).do, [], `${name}: once`)
  }
  assert.deepEqual(step(run([signInReady]).s, {type: "account-left"}).do, [], "with no opening, nothing")
})

// An opening that came to nothing is no sign-out: cyfr says the sign-in
// has something to say of it, and main shows that page again where it
// stands; nothing else of the sign-in changes. Signed in, on the box's
// screen, or with another opening under way, it changes nothing.
test("an opening that came to nothing shows the sign-in again where it stands, and is no sign-out", () => {
  const notSignedIn = {type: "not-signed-in", message: {type: "not-signed-in"}}
  for (const end of [accountFailed, {type: "account-left"}, accountLanded(`${ACCOUNT}/account/add#${SIGN_IN.nones[0].fragment}`)]) {
    const {s} = run([signInReady, opening(OPENED, 7), end])
    assert.deepEqual(step(s, notSignedIn), {state: s, do: [{signin: "again"}]}, end.type)
  }
  for (const [why, events, screen] of [["signed in", [ready]], ["another opening under way", [signInReady, opening(OPENED, 8)]],
    ["the box's screen", [ready], BOX]]) {
    const {s} = run(events, screen)
    assert.deepEqual(step(s, notSignedIn).do, [], why)
  }
})

test("a passkey's page that lost its page or did not load it is told once, as failed, the sign-in shown in its place, and main's own close tells nothing", () => {
  const told = (effects) => effects.filter((e) => e.send?.type.startsWith("account-"))
  const shown = [signInReady, opening(OPENED, 3)]
  const failed = run([...shown, accountFailed, accountFailed])
  assert.deepEqual(failed.effects.slice(-2), failedOf(3))
  assert.equal(told(failed.effects).length, 1)
  assert.equal(failed.s.name, "chooser", "the sign-in stays")
  for (const [why, event] of Object.entries({"signed in": signedIn, "signed out": signedOut, "another opening": opening(OPENED, 4), "cyfr gone": {type: "gone", why: "x"},
    "quitting": {type: "quit"}})) {
    assert.deepEqual(told(run([...shown, event]).effects), [], why)
  }
  assert.equal(step(run(shown).s, {type: "account-gone"}).do.length, 0, "no window of its own to close")
})

const CHOOSER = "http://127.0.0.1:7340/bootstrap/#on=app&notice=unleft"
const deviceLock = [locked(), forgot]
const shownNotices = (events, screen) => run(events, screen).effects.filter((x) => x.chooser).at(-1).chooser

test("a lock over a chooser that is keeping a notice leaves the notice there", () => {
  for (const [where, screen, events] of [["the app", "", unleft], ["the box's screen", BOX, boxUnleft]]) {
    assert.deepEqual(shownNotices(events, screen), ["unleft"], where)
    assert.deepEqual(shownNotices([...events, ...deviceLock], screen), ["unleft"], `${where}: cyfr's own lock`)
    assert.deepEqual(shownNotices([...events, ...deviceLock, ...deviceLock], screen), ["unleft"], `${where}: and another`)
  }
  assert.deepEqual(shownNotices([...boxUnleft, lost, locked()], BOX), ["unleft"], "main's own lock")
  assert.deepEqual(shownNotices([...boxUnleft, home(), boxOpened(), selects(BOB), late, ready], BOX), ["unleft"], "the same notice again is said once")
})

test("only a way on taken from the chooser clears what it was keeping", () => {
  const from = (over) => navigate({url: "http://127.0.0.1:7340/", showing: CHOOSER, ...over})
  for (const [where, screen, events] of [["the app", "", unleft], ["the box's screen", BOX, boxUnleft]]) {
    assert.deepEqual(shownNotices([...events, from({}), ...deviceLock], screen), [], `${where}: Use this device's key`)
    for (const [name, event] of [["a frame's load", from({target: "frame"})], ["a load refused", from({url: "https://evil.example/"})],
      ["a confirmation window's", from({window: "child"})], ["the chooser itself again", from({url: CHOOSER})],
      ...(screen ? [] : [["a lost page shown again", lost]]), ["a second launch", {type: "second-instance"}]]) {
      assert.deepEqual(shownNotices([...events, event, ...deviceLock], screen), ["unleft"], `${where}: ${name}`)
    }
  }
})

test("a second launch shows the content window, and nothing once ended", () => {
  assert.deepEqual(step(run(open).s, {type: "second-instance"}).do, [{show: true}])
  assert.deepEqual(step(run([...open, {type: "quit"}]).s, {type: "second-instance"}).do, [])
})

// cyfr update and uninstall ask the app to end with a launch of --quit
// (cmd/app_update.go askAppToQuit), until a launch finds none running.
test("a second launch with --quit ends the app as a quit does, from every state; the box's screen is shown, never ended", () => {
  const asked = {type: "second-instance", quit: true}
  for (const [name, events] of Object.entries({"starting": [], "the sign-in": [signInReady], "the chooser": [ready], "proposed": proposed, "open": open,
    "after cyfr ended": [...open, {type: "gone", why: "it exited (1)"}]})) {
    const quit = step(run(events).s, {type: "quit"})
    const next = step(run(events).s, asked)
    assert.deepEqual(next, quit, name)
    assert.equal(next.state.name, "ended", name)
    assert.deepEqual(next.do.at(-1), {quit: true}, name)
  }
  const s = run(boxOpen, BOX).s
  assert.equal(s.name, "open", "the box's screen opened")
  assert.deepEqual(step(s, asked), {state: s, do: [{show: true}]}, "the box's screen")
})

// One row or more for each act of ACTS: where it is pressed, and what
// follows only a press, in the state `from`, else with a CYFR open. An act
// with no row fails.
const CHOOSER_DOC = "http://127.0.0.1:7340/bootstrap/"
const DOCKER_PAGE = "https://docs.docker.com/engine/install/"
const PRESSES = {
  external: [
    {name: "Docker's page", event: navigate({url: DOCKER_PAGE, showing: atWays}),
      acted: (r) => r.do.some((e) => e.external?.url === DOCKER_PAGE)}],
  select: [
    {name: "a CYFR on the rail", event: selects(BOB), acted: (r) => r.do.some((e) => e.send?.type === "leave")}],
  connect: [
    {name: "+ on the rail", event: railed("/rail/connect"), acted: (r) => r.do.some((e) => e.send?.type === "leave")}],
  menu: [
    {name: "a row's menu on the rail", event: railed("/rail/menu?cyfr=" + encodeURIComponent(BOB) + "&name=Bob"), acted: (r) => r.do.some((e) => e.menu)}],
  name: [
    {name: "a row's new name on the rail", event: named(BOB, "Bob"), acted: (r) => r.do.some((e) => e.send?.type === "name")}],
  account: [
    {name: "the person on the rail", event: railed("/rail/account?name=%40ada"), acted: (r) => r.do.some((e) => e["account-menu"])}],
  signout: [
    {name: "Sign out on the rail's foot", event: railed("/rail/signout"), acted: (r) => r.do.some((e) => e.send?.type === "sign-out")}],
  update: [
    {name: "Update app on the rail", event: railed("/rail/update?step=app"), acted: (r) => r.do.some((e) => e.send?.type === "update-pressed")},
    {name: "Check for updates on the rail's foot, signed out", from: run([signInReady]).s, event: railed("/rail/update?step=check"),
      acted: (r) => r.do.some((e) => e.send?.type === "update-pressed")}],
  again: [
    {name: "the card's Try again", event: updated("/update/press?step=app"), acted: (r) => r.do.some((e) => e.send?.type === "update-pressed")}],
  start: [
    {name: "the question's yes", event: updated("/update/start?offer=4"),
      acted: (r) => r.do.some((e) => e.send?.type === "update" && e.send.fields.offer === 4)}],
  close: [
    {name: "the card's close", event: updated("/update/close"), acted: (r) => r.do.some((e) => e.send?.type === "update-closed")}],
  size: [
    {name: "the card's height", event: updated("/update/size?height=90&at=control&keys=0"), acted: (r) => r.do.some((e) => e.sized)}],
  onward: [
    {name: "Use this device's key", event: navigate({url: "http://127.0.0.1:7340/", showing: atWays}),
      acted: (r) => r.state.notices.length === 0}]
}

test("every act the person presses is in this table", () => {
  assert.deepEqual(Object.keys(PRESSES).sort(), Object.keys(ACTS).sort())
})

test("an act is no redirect, and is begun by the top frame's own document that offers it, at its origin", () => {
  const s = {...run(open).s, notices: ["unleft"]}
  const askers = ["top", "frame-inside", "frame-outside", "none"]
  const documents = {chooser: CHOOSER_DOC, "the chooser as main loads it": atWays, "the device's pages": "http://127.0.0.1:7340/",
    "the CYFR's page": HOME + "/login", "the account's page": OPENED, "another site": "https://evil.example/bootstrap/",
    "the chooser's path at the CYFR": HOME + "/bootstrap/", "the chooser's path on another port": "http://127.0.0.1:7341/bootstrap/",
    "the CYFR's host on another port": HOME + ":9443/login", "the account's path on another port": ACCOUNT + ":9443/account/add",
    "the rail": RAIL_DOC, "the rail's path on another port": "http://127.0.0.1:7341/rail/", "the update's card": UPDATE_DOC,
    "the card's path on another port": "http://127.0.0.1:7341/update/", none: ""}
  const offers = {external: ["chooser", "the chooser as main loads it"], select: ["the rail"], connect: ["the rail"], menu: ["the rail"],
    name: ["the rail"], account: ["the rail"], signout: ["the rail"], onward: ["chooser", "the chooser as main loads it"], update: ["the rail"],
    start: ["the update's card"], again: ["the update's card"], close: ["the update's card"], size: ["the update's card"]}
  for (const [act, rows] of Object.entries(PRESSES)) {
    for (const {name, event, acted, from = s} of rows) {
      for (const redirect of [false, true]) {
        for (const asker of askers) {
          for (const [whose, by] of Object.entries(documents)) {
            // The engine's shape of a redirect: the first document's frame is
            // still the initiator, and the window still shows it.
            const r = step(from, {...event, redirect, asker, by})
            const press = !redirect && asker === "top" && offers[act].includes(whose)
            assert.equal(acted(r), press, `${name}: redirect ${redirect}, by ${asker} of ${whose}`)
            if (!press && act !== "onward") assert.equal(r.allow, false, `${name}, refused: ${redirect} ${asker} ${whose}`)
          }
        }
      }
    }
  }
})

test("on the box's screen the chooser sets nothing up and the rail has no account to sign out, from any page of it", () => {
  // An update is the box's only with a CYFR open, its device unlocked: on
  // the chooser, its lock page, none of its presses acts.
  const states = {"the chooser": run([ready], BOX).s, "a CYFR open": run(boxOpen, BOX).s}
  for (const [where, s] of Object.entries(states)) {
    for (const act of where === "the chooser" ? ["external", "account", "signout", "update", "again", "start"] : ["external", "account", "signout"]) {
      for (const {name, event, acted} of PRESSES[act]) {
        for (const by of ["http://127.0.0.1:7340/", CHOOSER_DOC, atWays, RAIL_DOC, UPDATE_DOC]) {
          const r = step(s, {...event, by, showing: by})
          assert.ok(!acted(r), `${where}: ${name} from ${by} acted`)
          assert.equal(r.allow, false, `${where}: ${name} from ${by} loaded`)
          assert.ok(!r.do.some((e) => e.external || e.page || e.forget), `${where}: ${name} from ${by}: ${JSON.stringify(r.do)}`)
        }
      }
    }
    const setup = step(s, railed("/rail/setup"))
    assert.ok(setup.allow === false && setup.do.length === 0 && setup.state === s, `${where}: Set up on the rail did something`)
  }
})

// On the box's screen an update is pressed as on a desktop, with a CYFR open;
// a lock closes the card in the one lock step, as it closes the content.
test("on the box's screen an update is pressed with a CYFR open, and a lock closes its card", () => {
  const s = run(boxOpen, BOX).s
  assert.deepEqual(step(s, railed("/rail/update?step=app")).do, [pressedStep("app")])
  assert.ok(PRESSES.start[0].acted(step(s, {...PRESSES.start[0].event, by: UPDATE_DOC, showing: UPDATE_DOC})), "a question's yes is sent to cyfr")
  const locked = step(s, {type: "locked", message: {type: "locked"}})
  assert.ok(locked.do.some((e) => e.unupdate) && locked.do.some((e) => e.close), `a lock closes the card with the content: ${JSON.stringify(locked.do)}`)
  const desk = run(open).s
  assert.ok(!step(desk, {type: "locked", message: {type: "locked"}}).do.some((e) => e.unupdate), "on a desktop a lock leaves it to cyfr")
})

test("This box on the rail is the box's alone: on its screen it leaves the CYFR open and opens the chooser at This box", () => {
  const box = railed("/rail/box")
  const s = run(boxOpen, BOX).s
  const r = step(s, box)
  assert.equal(r.allow, false)
  assert.ok(r.do.some((e) => e.send?.type === "leave"), "the CYFR open is left first")
  const id = r.state.departing
  const done = [parted(id), leftOf(id)].reduce((x, e) => step(x.state, e), r)
  assert.deepEqual(done.do.filter((e) => e.chooser), [{chooser: [], way: "box"}])
  const atChooser = run([ready], BOX).s
  assert.deepEqual(step(atChooser, box).do, [{close: true}, {chooser: [], way: "box"}], "from the chooser at once")
  const there = run(open).s
  const refused = step(there, box)
  assert.ok(refused.allow === false && refused.do.length === 0 && refused.state === there, "a desktop's rail has no This box")
})

// CYFR is set up in its one folder: the chooser has no Change…. No address
// under the chooser's is an act of main's: one there asks the system
// nothing, sends cyfr nothing and never loads.
test("an address under the chooser's is no act: it asks nothing and never loads", () => {
  for (const [where, screen, opened] of PLACES) {
    for (const s of [run([ready], screen).s, run(opened, screen).s]) {
      for (const tail of ["pick", "pick?epoch=3&pick=2", "folder", "again", "signin"]) {
        const r = step(s, navigate({url: CHOOSER_DOC + tail, showing: CHOOSER_DOC, by: CHOOSER_DOC}))
        assert.equal(r.allow, false, `${where}: ${tail} never loads`)
        assert.deepEqual(r.do, [], `${where}: ${tail} does nothing`)
      }
    }
  }
})

test("a web link of the CYFR open's own page opens in the person's browser and no window; from anywhere else, nothing", () => {
  const url = "https://example.org/post?x=1"
  const page = HOME + "/threads/thr_1"
  const asked = (s, over = {}) => step(s, {type: "open-window", url, by: page, ...over})
  const s = run(open).s
  assert.deepEqual(asked(s), {state: s, open: "deny", do: [{external: {url}}]})
  assert.deepEqual(asked(s, {url: ACCOUNT + "/account/devices"}), {state: s, open: "deny", do: [{external: {url: ACCOUNT + "/account/devices"}}]},
    "the account service's page, which Settings links to")
  for (const [why, over] of [["from the chooser's page", {by: READY}], ["from the update's card", {by: "http://127.0.0.1:7340/update/"}],
    ["from another origin's page", {by: "https://example.org/"}], ["from no document", {by: ""}],
    ["a file", {url: "file:///etc/passwd"}], ["a script", {url: "javascript:alert(1)"}],
    ["an address with a credential", {url: "https://ada:secret@example.org/"}], ["the CYFR's own page", {url: HOME + "/threads"}],
    ["the device's page", {url: "http://127.0.0.1:7340/unlock"}]]) {
    assert.deepEqual(asked(s, over), {state: s, open: "deny", do: []}, why)
  }
  for (const before of [[signInReady], open]) {
    const there = run(before).s
    assert.deepEqual(asked(there, {by: "http://127.0.0.1:7340/"}), {state: there, open: "deny", do: [{external: {url}}]}, "the terms, from the device's pages")
  }
  for (const [why, events] of [["at the chooser", [ready]], ["at the sign-in", [signInReady]], ["proposed", proposed], ["locking", [...open, locked()]]]) {
    const at = run(events).s
    assert.deepEqual(asked(at), {state: at, open: "deny", do: []}, why)
  }
  const onBox = run(boxOpen, BOX).s
  assert.equal(onBox.name, "open")
  assert.deepEqual(asked(onBox), {state: onBox, open: "deny", do: []}, "on the box's screen")
  assert.equal(step(onBox, navigate({url, showing: page})).allow, false, "the top frame's navigation to it")
  assert.equal(step(run(open).s, navigate({url, showing: page, target: "frame", asker: "frame-inside", by: ""})).allow, false,
    "a frame's navigation to it")
})

test("the chooser's links open in the person's browser: Docker's pages, as the vectors name them, and none other", () => {
  const vectors = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/desktop-process.json", import.meta.url)))
  assert.deepEqual(EXTERNAL, vectors["external_pages"])
  const s = run([ready]).s
  for (const url of EXTERNAL) {
    assert.deepEqual(step(s, navigate({url, showing: CHOOSER_DOC, by: CHOOSER_DOC})), {state: s, allow: false, do: [{external: {url}}]})
  }
  for (const url of ["https://www.docker.com/", "https://docs.docker.com/engine/install/ubuntu/", "https://evil.example/",
    "http://docs.docker.com/engine/install/", DOCKER_PAGE + "#x"]) {
    const r = step(s, navigate({url, showing: CHOOSER_DOC, by: CHOOSER_DOC}))
    assert.equal(r.allow, false, url)
    assert.deepEqual(r.do, [], url)
  }
})

// The box's screen and its cyfr agree from any order of their messages.
// cyfr's side is the service the desktop runs (internal/desktop.Service),
// modelled here as it is written: ready first; the chooser's press (its
// resume of the last one or of This box, or the person's) proposes the
// CYFR as the next attempt, one at a time; main's home-ready for the
// current attempt commits it while no lock came since the press, and cyfr
// says opened; every lock, its own (two, and a keyboard that ends), main's
// or a leave, moves the epoch on, ends a proposal unopened and says locked
// naming the CYFR committed, or none. Every order of those, of delivering
// either side's messages, of the clears ending and of one lost page of
// main's (every state they reach, each walked once), ends with main and
// cyfr keeping to the same CYFR: main open on the one cyfr committed,
// showing the chooser, which goes on to the device's pages by itself, or
// at the chooser keeping to none where nothing was committed; never ended.
// cyfr's own end, at any point, is its last lock, saying ending and
// nothing after it, and then its exit reaching main, in either order with
// what is still on the way: main ends showing nothing, and opens no window
// once it read ending.
test("the screen ends on the CYFR its cyfr committed whatever the order of their messages", () => {
  const CYFR = "http://h-xeypbemm44chehc5.localhost:4000"
  // split models a cyfr whose lock moves its epoch in one step and tells
  // main in a later one (what review 9900 found): a selection begun between
  // the two is told before the lock's locked, which names what was
  // committed at the first step.
  const initialWorld = (endable, split = false) => ({
    main: initial(BOX),
    go: {ready: false, epoch: 0, attempt: 0, proposed: null, committed: "", presses: 2, locks: 2, keyboard: 1,
      ending: false, exited: false, endable, split, telling: []},
    toMain: [], toGo: [], pending: [], showing: "", lost: 1, trace: []
  })
  const clone = (w) => structuredClone(w)
  const lock = (w) => {
    if (w.go.ending) return
    w.go.epoch++
    w.go.proposed = null
    const m = {type: "locked", message: w.go.committed ? {type: "locked", home: w.go.committed} : {type: "locked"}}
    if (w.go.split) w.go.telling.push(m)
    else w.toMain.push(m)
  }
  const carry = (w, next) => {
    w.main = next.state
    for (const effect of next.do) {
      if (effect.send) w.toGo.push({type: effect.send.type, ...(effect.send.fields ?? {})})
      if (effect.forget) w.pending.push(forgot)
      if (effect.part) w.pending.push({type: "parted", id: effect.part.id})
      if (effect.chooser) w.showing = "chooser"
      if (effect.chooser && w.endingRead) w.openedForEnding = true
      if (effect.close) w.showing = ""
      if (effect.end || effect.quit) w.ended = JSON.stringify(effect)
    }
  }
  const moves = (w) => {
    const out = []
    if (w.ended) return out
    if (w.toMain.length) {
      out.push(["to main", (x) => {
        const m = x.toMain.shift()
        if (m.type === "ending") x.endingRead = true
        carry(x, step(x.main, m.type === "ready" ? m : {type: m.type, home: m.home, message: m.message}))
      }])
    }
    if (w.toGo.length) {
      out.push(["to cyfr", (x) => {
        const m = x.toGo.shift()
        if (x.go.ending) return
        const p = x.go.proposed
        if (m.type === "home-ready" && p && m.attempt === p.attempt && p.epoch === x.go.epoch) {
          x.go.proposed = null
          x.go.committed = CYFR
          x.toMain.push(boxOpened(CYFR, p.attempt))
        }
        if (m.type === "lock") lock(x)
        if (m.type === "leave") {
          lock(x)
          x.go.committed = ""
          x.toMain.push(leftOf(m.id))
        }
      }])
    }
    if (w.pending.length) out.push(["a clear or a teardown ends", (x) => carry(x, step(x.main, x.pending.shift()))])
    if (w.go.telling.length) out.push(["cyfr tells a lock", (x) => x.toMain.push(x.go.telling.shift())])
    if (!w.go.ready) {
      out.push(["cyfr says ready", (x) => {
        x.go.ready = true
        x.toMain.push(ready)
      }])
    }
    // The chooser asks cyfr itself; it shows only once main loaded it.
    if (w.go.ready && !w.go.ending && w.go.presses > 0 && w.showing === "chooser" && !w.go.proposed && !w.go.committed) {
      out.push(["the chooser presses", (x) => {
        x.go.presses--
        x.go.attempt++
        x.go.proposed = {attempt: x.go.attempt, epoch: x.go.epoch}
        x.toMain.push(home(CYFR, x.go.attempt))
      }])
    }
    if (w.go.endable && !w.go.ending) {
      out.push(["cyfr ends", (x) => {
        x.go.ending = true
        if (x.go.ready) x.toMain.push({type: "ending", message: {type: "ending"}})
      }])
    } else if (w.go.ending && !w.go.exited) {
      out.push(["cyfr's exit reaches main", (x) => { x.go.exited = true; carry(x, step(x.main, {type: "gone", why: "it exited (0)"})) }])
    }
    if (w.go.locks > 0 && !w.go.ending) out.push(["cyfr locks", (x) => { x.go.locks--; lock(x) }])
    if (w.go.keyboard > 0 && !w.go.ending) out.push(["the keyboard ends", (x) => { x.go.keyboard--; lock(x) }])
    if (w.lost > 0 && w.main.name !== "starting") out.push(["main's page is lost", (x) => { x.lost--; carry(x, step(x.main, {type: "lost"})) }])
    return out
  }
  const seen = new Set()
  let ends = 0
  let opened = 0
  let endings = 0
  const walk = (w) => {
    const key = JSON.stringify({...w, trace: undefined})
    if (seen.has(key)) return
    seen.add(key)
    const next = moves(w)
    if (next.length === 0) {
      ends++
      if (w.go.ending) {
        assert.ok(!w.openedForEnding, `a window opened once main read cyfr's ending, after ${w.trace.join(" > ")}`)
        assert.ok(w.ended && w.showing === "", `it ended ${w.main.name} showing "${w.showing}" after ${w.trace.join(" > ")}`)
        endings++
        return
      }
      assert.ok(!w.ended, `it ended (${w.ended}) after ${w.trace.join(" > ")}`)
      const kept = w.main.name === "open" ? w.main.home : ""
      assert.ok(["open", "chooser"].includes(w.main.name) && kept === w.go.committed && w.showing === "chooser",
        `it ended ${w.main.name} keeping to "${kept}" (cyfr: "${w.go.committed}") showing "${w.showing}" after ${w.trace.join(" > ")}`)
      if (kept) opened++
      return
    }
    for (const [name, move] of next) {
      const x = clone(w)
      x.trace.push(name)
      move(x)
      walk(x)
    }
  }
  walk(initialWorld(false))
  assert.ok(ends > 0 && opened > 0 && endings === 0 && seen.size > 500, `only ${seen.size} states were walked (${opened} open)`)
  walk(initialWorld(true))
  assert.ok(endings > 0, "no walk ended with cyfr's end")
  // The model tells the split lock apart: some order strands main.
  seen.clear()
  assert.throws(() => walk(initialWorld(false, true)), /keeping to "" \(cyfr: "http:\/\/h-xeypbemm44chehc5\.localhost:4000"\)/,
    "a lock told apart from its epoch's move strands no selection in this model, so it would not see one")
})

test("ending is the last word of a run: after it main ends, and a left, which the vectors say never follows, changes nothing", () => {
  const vectors = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/desktop-process.json", import.meta.url)))
  assert.ok(vectors["endings"].length > 0)
  for (const {name, from_cyfr: said} of vectors["endings"]) {
    let s = run(boxOpen, BOX).s
    const effects = []
    for (const m of said) {
      const r = step(s, {type: m.type, message: m})
      s = r.state
      effects.push(...r.do)
    }
    assert.equal(s.name, "ended", name)
    assert.ok(effects.some((e) => e.quit), name)
    const after = step(s, leftOf(7))
    assert.deepEqual([after.state, after.do], [s, []], name)
  }
})

test("an attempt's number only goes up: a home not above the highest proposed changes nothing, while proposed, locking, or after a lock or a departure to the chooser", () => {
  for (const [where, screen, opens] of [["the app", "", openedAt], ["the box's screen", BOX, boxOpened]]) {
    const newer = run([ready, home(HOME, 2)], screen).s
    for (const older of [home(BOB, 1), home(HOME, 1), home(BOB, 2)]) {
      assert.deepEqual(step(newer, older), {state: newer, do: []}, `${where}, ${newer.name}: attempt ${older.message.attempt}`)
    }
    const locking = run([ready, home(), opens(), locked(HOME), home(BOB, 3)], screen).s
    assert.equal(locking.name, "locking", where)
    assert.deepEqual(step(locking, home(BOB, 2)), {state: locking, do: []}, `${where}, while locking`)
    const ends = {
      "a lock while proposed and its end": [ready, home(HOME, 2), locked(), forgot],
      "a lock and its end": [ready, home(HOME, 2), opens(HOME, 2), locked(), forgot],
      "a departure": [ready, home(HOME, 2), opens(HOME, 2), selects(BOB), parted(1), leftOf(1)],
    }
    for (const [end, events] of Object.entries(ends)) {
      const back = run(events, screen).s
      assert.equal(back.name, "chooser", `${where}: ${end}`)
      for (const older of [home(BOB, 2), home(BOB, 1)]) {
        assert.deepEqual(step(back, older), {state: back, do: []}, `${where}: ${end}, at ${back.name}: attempt ${older.message.attempt} again`)
      }
      assert.equal(step(back, home(BOB, 3)).state.name, "proposed", `${where}: ${end}: the next attempt is proposed`)
    }
  }
})

// A lock while a CYFR is proposed holds the proposal: its opened crossing
// the lock, and the locked naming it, keep main to that CYFR.
test("a proposal crossed by a lock is kept when main keeps to it", () => {
  const {s} = run([ready, home(), lost, boxOpened(), locked(HOME), forgot], BOX)
  assert.deepEqual({name: s.name, home: s.home}, {name: "open", home: HOME})
})
