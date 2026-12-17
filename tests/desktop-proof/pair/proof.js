// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Two CYFRs in one app window (../README.md, the `pair` shape): A, x.test,
// and B, b.test, whose people's accounts are both at the account service
// dir.test, both set up by one account @desk-a. The app signs in once, by
// an approval on the second client, and that one key opens both.
//
// The CYFRs here have domain addresses, which carry no port
// (CYFR_PUBLIC_URL is exactly https://<CYFR_HOST>; only a proxy's names
// one), so two of them on one hostname cannot be run: the two differ by
// name.
//
// The app is launched three times: `pair`, one sign-in and both CYFRs moved
// between, ended by a kill while B is being selected; `selected`, its six
// words asked once and A open again by itself, then signed out; `returned`,
// still signed out, another account signed in and out, the first one back
// with both its CYFRs, B forgotten, and a cyfr that does not let go in time
// ended and started afresh.

import {readFileSync, writeFileSync} from "node:fs"
import path from "node:path"

import {BrowserWindow, app} from "electron"

import {connectTo, makeAccount, prismAt, returnAs, setUp, signInByCode, signInByPhone, signInPage, signOut, unlock} from "../account.js"
import {HOME, NAME, PROBE, accountShown, answerWith, atBootstrap, atDevice, childOfThis, chooserWindow, closedOut, content, fault, fromApp,
  history, inputs, js, judged, literal, opens, pickFromMenus, press, questions, rail, refused, row, rows, run, said, secondClient, seen,
  select, sessionCookie, signedOut, waitFor} from "../lib.js"

// B, reading accounts at the account service A reads them at.
const SECOND = inputs.second
const A_HOST = new URL(HOME).hostname
const B_HOST = new URL(SECOND).hostname
const OTHER = "desk-b"
const CALLED = "The studio"
const UNLEFT = "The CYFR you left did not let go in time, so the app started again and opened nothing. Choose a CYFR on the left to open it."
// Where this launch's six words wait for the next: the app's own user's file
// in the proof's container, out of what the run keeps.
const WORDS = path.join(app.getPath("home"), "proof-words")

// The device's pages the app went to since `from`: the ones that ask for
// something. A CYFR opened by the app's key shows none.
const askedSince = (from) => history.slice(from).filter((url) => atDevice(url) && !/^\/(rail|update)\//.test(new URL(url).pathname))

// A mark of the proof's own in what the CYFR's page `w` at `home` keeps, a
// cookie and an item of its local storage.
async function plant(w, home, name) {
  await w.webContents.session.cookies.set({url: home, name, value: "1", secure: true, expirationDate: Math.floor(Date.now() / 1000) + 3600})
  await js(w.webContents, `localStorage.setItem("proof", ${literal(name)}); 1`)
}

// What the store of the content `w` keeps: every cookie's name and site, and
// the proof's mark in the local storage of each CYFR's origin, read by a
// window of the proof's own in that store on a document that sets no cookie.
async function storageOf(w) {
  const ses = w.webContents.session
  const cookies = (await ses.cookies.get({})).map((c) => `${c.name}@${c.domain}`)
  const local = {}
  const probe = new BrowserWindow({show: false, webPreferences: {session: ses}})
  probe.webContents.setUserAgent(PROBE)
  try {
    for (const home of [HOME, SECOND]) {
      await probe.loadURL(home + "/favicon.ico")
      local[home] = await js(probe.webContents, `localStorage.getItem("proof")`)
    }
    return {cookies, local}
  } finally {
    probe.destroy()
  }
}

// The app's own requests `host`'s front saw.
const appSeen = async (host) => (await seen(host)).filter(fromApp)

// The rail's row of `home` called `name`, as a person renames it, by the
// engine's own input events: the pointer's other button on the row, Rename
// in its menu, the name typed in its place, and Return.
async function rename(home, name) {
  pickFromMenus("Rename")
  const wc = rail().webContents
  const at = await js(wc, `(() => { const r = [...document.querySelectorAll("#cyfrs a")].find((a) => a.title === ${literal(home)}).getBoundingClientRect()
    return {x: Math.round(r.x + r.width / 2), y: Math.round(r.y + 20)} })()`)
  for (const type of ["mouseDown", "mouseUp"]) wc.sendInputEvent({type, button: "right", clickCount: 1, ...at})
  await waitFor(() => js(wc, `document.hasFocus() && document.activeElement.tagName === "INPUT"`), "the row taking a name")
  await wc.insertText(name)
  for (const type of ["keyDown", "char", "keyUp"]) wc.sendInputEvent({type, keyCode: "Return"})
  return waitFor(async () => (await rows()).find((r) => r.cyfr === home)?.name === name, "the row's new name")
}

// What the rail's page holds and what its credential may do: each
// change cyfr serves, asked with the rail's read credential from the
// rail's own page.
// The credential is tried where the run token goes, the chooser's
// header, and in a body, where a page would hold it.
const railTries = (home) => js(rail().webContents, `(async () => {
  const read = sessionStorage.getItem("read") || ""
  const post = (p, body, header) => fetch(p, {method: "POST", headers: {"Content-Type": "application/json", ...(header ? {"Cyfr-Run": read} : {})},
    body: JSON.stringify(header ? {epoch: 0, ...body} : {token: read, epoch: 0, ...body})}).then((r) => r.status, () => "failed")
  const tried = {}, inBody = {}
  for (const [p, body] of [["/bootstrap/state", {}], ["/bootstrap/connect", {address: ${literal(home)}}],
    ["/bootstrap/cancel", {cyfr: ${literal(home)}}], ["/bootstrap/start", {run: 0}],
    ["/bootstrap/open", {run: 0}], ["/bootstrap/docker", {}]]) {
    tried[p] = await post(p, body, true)
    inBody[p] = await post(p, body, false)
  }
  return {tried, inBody, kept: Object.keys(sessionStorage), url: location.href, history: history.length}
})()`)

async function pairPhase() {
  const second = await secondClient()
  await makeAccount(second)
  await setUp(second, HOME, inputs.setup_token)
  await setUp(second, SECOND, inputs.second_setup_token)
  row("two_set_up", true, "one account set up both CYFRs on the second client", {})

  // one_sign_in: signed in once, the app opens A and then B by its one key:
  // from the sign-in on no page asks for anything; the rail lists both,
  // named CYFR and CYFR 2, in that order, though B's address comes first.
  const passphrase = await signInByPhone(second)
  writeFileSync(WORDS, passphrase, {mode: 0o600})
  const from = history.length
  const a = await connectTo(HOME)
  await plant(a, HOME, "proof_a")
  const aCookie = await sessionCookie(a)
  const aSession = a.webContents.session
  const pressed = Date.now()
  await press("/rail/connect")
  const b = await connectTo(SECOND)
  await plant(b, SECOND, "proof_b")
  const listed = await rows()
  row("one_sign_in", !!aCookie && !!await sessionCookie(b, SECOND) && askedSince(from).length === 0 &&
    JSON.stringify(listed) === JSON.stringify([{cyfr: HOME, name: "CYFR", open: false}, {cyfr: SECOND, name: "CYFR 2", open: true}]),
  "signed in once, the app opens both CYFRs with nothing more asked, and lists them", {asked: askedSince(from), listed})

  // a_socket_first: A's live socket is closed at A's front before the app
  // asks anything of B. The upgrades are those open at the press.
  const live = (await appSeen(A_HOST)).filter((r) => r.upgrade && r.at < pressed && (r.closedAt === undefined || r.closedAt > pressed))
  const firstAtB = Math.min(...(await appSeen(B_HOST)).filter((r) => r.at >= pressed).map((r) => r.at))
  row("a_socket_first", live.length > 0 && Number.isFinite(firstAtB) && live.every((r) => r.closedAt !== undefined && r.closedAt < firstAtB),
    "A's live sockets were closed at A's front before B's first request", {live: live.map((r) => ({path: r.path, at: r.at, closedAt: r.closedAt ?? null})), firstAtB})

  // apart: B's pages are in a store of their own, which holds nothing of
  // A's, and neither front saw a cookie of the other's; A's session ended
  // as A was left.
  const bStore = await storageOf(b)
  const [bSaw, aSaw] = [(await appSeen(B_HOST)).filter((r) => r.cookies?.includes("proof_a")), (await appSeen(A_HOST)).filter((r) => r.cookies?.includes("proof_b"))]
  const aAfter = await waitFor(async () => { const answer = await opens(aCookie); return refused(answer) ? answer : null }, "A's session ended")
  row("apart", b.webContents.session !== aSession && bStore.cookies.includes(`proof_b@${B_HOST}`) && bStore.local[SECOND] === "proof_b" &&
    !bStore.cookies.some((c) => c.endsWith(`@${A_HOST}`)) && bStore.local[HOME] === null && bSaw.length === 0 && aSaw.length === 0 && refused(aAfter),
  "B's pages keep a store of their own with nothing of A's, neither CYFR is sent a cookie of the other's, and the session at A ended as A was left",
  {bStore, bSaw: bSaw.length, aSaw: aSaw.length, aAfter})

  // a_again: A on the rail opens A again by the same key, nothing asked,
  // under a session and in a store made fresh.
  let again
  await judged("a_again", "A on the rail opens A again with nothing asked, under a new session in a fresh store", async () => {
    const at = history.length
    await select(HOME)
    again = await prismAt(HOME)
    const [cookie, store] = [await sessionCookie(again), await storageOf(again)]
    return [askedSince(at).length === 0 && !!cookie && cookie !== aCookie && !store.cookies.includes(`proof_a@${A_HOST}`) && store.local[HOME] === null,
      {asked: askedSince(at), same: cookie === aCookie, store}]
  })

  // restarted: A's front cuts every connection and takes none, as A does
  // while it restarts: the app lets go of it and says it keeps trying, and
  // once A answers again it is open by itself, nothing pressed or asked.
  await judged("restarted", "a CYFR whose connections end and that does not answer, as one restarting, opens again by itself once it answers, with nothing asked", async () => {
    const at = history.length
    let words
    await fault(A_HOST, "down", {cut: true})
    try {
      words = await waitFor(async () => {
        const c = content()
        if (!c || !atBootstrap(c.webContents.getURL()) || c.webContents.isLoading()) return null
        const notice = await js(c.webContents, `document.querySelector("#notice").textContent`)
        return notice.endsWith("The app keeps trying.") ? notice : null
      }, "the chooser while A does not answer")
    } finally {
      await fault(A_HOST, "none")
    }
    again = await prismAt(HOME)
    return [askedSince(at).length === 0 && !!await sessionCookie(again), {words, asked: askedSince(at)}]
  })

  // read_only: the rail's page holds its read credential alone, in no
  // address, and cyfr refuses that credential every change.
  const tries = await railTries(SECOND)
  row("read_only", Object.values(tries.tried).every((s) => s === 403) && Object.values(tries.inBody).every((s) => s === 400) &&
    tries.kept.join() === "read" && !/#|token|read=/.test(tries.url),
    "the rail's page keeps its read credential alone and in no address, and cyfr refuses it every change", tries)

  // renamed: Rename in a row's menu takes the person's own name for that
  // CYFR, in its place.
  await rename(SECOND, CALLED)
  row("renamed", (await rows()).map((r) => r.name).join() === `CYFR,${CALLED}`, "Rename gives a CYFR the person's own name on this computer", {rows: await rows()})

  // Killed while B is being selected: A left, B not yet open.
  const saidBefore = said.length
  await select(SECOND)
  await waitFor(() => said.slice(saidBefore).some((l) => l.startsWith("left: ")), "the departure from A")
  return "kill"
}

async function selectedPhase() {
  // kill_selecting: killed while B was being selected and launched again,
  // the app asks for its six words once and opens A, the last one opened, by
  // itself; both are listed as they were called.
  const passphrase = readFileSync(WORDS, "utf8")
  let w
  await judged("kill_selecting", "killed while B was being selected, the app asks for its six words once, then opens A again by itself and lists both as they were called", async () => {
    await unlock(passphrase)
    const at = history.length
    w = await prismAt(HOME)
    const listed = await rows()
    return [askedSince(at).length === 0 && listed.map((r) => r.name).join() === `CYFR,${CALLED}` && listed.find((r) => r.cyfr === HOME).open, {listed, asked: askedSince(at)}]
  })

  // signed_out: Sign out at the rail's foot ends the session at the CYFR
  // open, posts it no sign-out, and leaves the sign-in alone in the window.
  const out = await closedOut(w, "Sign out", () => signOut())
  row("signed_out", out.before.opens && refused(out.after) && out.closedAtOnce && out.signOuts.length === 0 && out.shows.heading === "Welcome to CYFR" && !out.shows.rail,
    "Sign out closes everything at once, ends the session, and leaves the sign-in alone in the window", out)
  return "quit"
}

async function returnedPhase() {
  // stays_out: launched again after a sign-out the app shows no CYFR, no
  // name and no list.
  const w = await signInPage()
  const shows = await js(w.webContents, `document.body.innerText`)
  const reached = [A_HOST, B_HOST].map((h) => seen(h))
  row("stays_out", await signedOut() && ![HOME, SECOND, NAME, CALLED].some((t) => shows.includes(t)),
    "launched again after a sign-out, the app shows the sign-in alone: no CYFR, no name and no list", {signedOut: await signedOut()})
  const before = (await Promise.all(reached)).map((r) => r.length)

  // another_account: @desk-b, signed in with its recovery code, finds an
  // app with no CYFR in it, and nothing of @desk-a's reaches either.
  const second = await secondClient()
  const recovery = await makeAccount(second, OTHER)
  await signInByCode(recovery)
  await chooserWindow()
  const [theirs, called] = [await rows(), await accountShown()]
  const after = await Promise.all([A_HOST, B_HOST].map(async (h, i) => (await seen(h)).slice(before[i]).filter(fromApp).length))
  row("another_account", theirs.length === 0 && called === `@${OTHER}` && after.every((n) => n === 0),
    "another account signed in to the same app finds none of the first one's CYFRs", {theirs, called, reached: after})
  pickFromMenus("")
  await signOut()

  // same_returns: @desk-a back by its name and six words: both CYFRs as it
  // left them, the last one open by itself, the other by one press.
  const at = history.length
  await returnAs(NAME, readFileSync(WORDS, "utf8"))
  await prismAt(HOME)
  const back = await rows()
  await select(SECOND)
  await prismAt(SECOND)
  const asked = askedSince(at).filter((url) => !["/", "/return"].includes(new URL(url).pathname))
  row("same_returns", back.map((r) => `${r.cyfr} ${r.name}`).join() === `${HOME} CYFR,${SECOND} ${CALLED}` && asked.length === 0,
    "the first account back by its name and six words brings both its CYFRs, each open with nothing more asked", {back, asked})

  // forgotten: Forget, confirmed for the name its row shows and its address,
  // of the CYFR open.
  pickFromMenus("Forget this CYFR on this computer")
  answerWith("Forget")
  await press("/rail/menu?cyfr=" + encodeURIComponent(SECOND) + "&name=" + encodeURIComponent(CALLED))
  await chooserWindow()
  const gone = await waitFor(async () => (await rows()).some((r) => r.cyfr === SECOND) ? null : rows(), "the rail without B")
  row("forgotten", gone.length === 1 && gone[0].cyfr === HOME && questions.at(-1).message === `Forget ${CALLED} on this computer?` &&
    questions.at(-1).detail.startsWith(`The CYFR at ${SECOND} leaves`),
    "Forget names the CYFR, leaves it and takes it off the rail, and A stays", {gone, question: questions.at(-1)})

  // unleft: a cyfr that does not let go of A in time is ended and a fresh
  // one started, which opens nothing: it asks for the six words, and says
  // why at the chooser once they are given.
  await select(HOME)
  await prismAt(HOME)
  const old = childOfThis("desktop-serve")
  process.kill(old, "SIGSTOP")
  const pressed = Date.now()
  const shownBefore = history.length
  await press("/rail/connect")
  await waitFor(() => askedSince(shownBefore).length > 0, "the app's page from a fresh cyfr", 60_000)
  const waited = Date.now() - pressed
  const fresh = childOfThis("desktop-serve")
  await unlock(readFileSync(WORDS, "utf8"))
  const told = await waitFor(async () => {
    const c = content()
    if (!c || c.webContents.isLoading() || !atBootstrap(c.webContents.getURL())) return null
    return await js(c.webContents, `document.querySelector("#notice").textContent`) || null
  }, "the chooser after a cyfr that did not let go")
  // From the fresh cyfr's first page on: A's page, open until the press, may
  // still change its own address as it goes.
  const homeOpened = history.slice(history.indexOf(askedSince(shownBefore)[0], shownBefore)).some((url) => url.startsWith(HOME + "/"))
  row("unleft", told === UNLEFT && waited >= 20_000 && fresh !== old && !homeOpened,
    "a cyfr that did not let go in 20 s is ended, and a fresh one opens nothing and says why", {waited, fresh: fresh !== old, told, homeOpened})
  return {system: ["system_quit", "ended by the system at the chooser, the app quits, and never from inside the engine's before-quit"]}
}

run("pair", {pair: pairPhase, selected: selectedPhase, returned: returnedPhase})
