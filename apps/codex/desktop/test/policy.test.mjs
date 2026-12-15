// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {fragment} from "../../../cyfr/assets/account/sign_in.js"
import {
  LOOPBACK, SWITCHES, accountLoad, contentNavigation, contentOpen, documentHeaders, grants, homeMessage, printed, readHop,
  railPress, relyingParty, screenProject, unlistedSwitch, updatePress
} from "../src/policy.js"

const processes = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/desktop-process.json", import.meta.url)))
const signIn = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/sign_in.json", import.meta.url)))
const home = signIn["home"]
const account = "https://accounts.example.com"
const ready = {home, account, accountRoad: true}
const linux = {home, account, accountRoad: false}
const before = {home: "", account: "", accountRoad: true}

// A navigation of a content window's top frame from `from`, or of a frame.
const top = (url, state, showing = home + "/login", asker = "top") => contentNavigation({url, target: "top", asker, showing}, state)
const frame = (url, state, asker = "frame-inside") => contentNavigation({url, target: "frame", asker, showing: home + "/"}, state)

test("a content window loads the device's pages, then the selected CYFR, and nothing else", () => {
  assert.equal(top(LOOPBACK + "/bootstrap/", before, ""), "block", "the chooser is main's alone to load")
  assert.equal(top(LOOPBACK + "/", before, ""), "allow", "the device's pages")
  assert.equal(top(home + "/", before), "block", "the CYFR before main keeps to it")
  assert.equal(top(home + "/threads?x=1", ready), "allow")
  assert.equal(top(account + "/account/new#x", ready), "hop", "the page that makes an account, a hop")
  assert.equal(top(account + "/account/new#x", linux), "block", "no account road on Linux")
  for (const chooser of [LOOPBACK + "/bootstrap/", LOOPBACK + "/bootstrap/#token=t&road=passkey"]) {
    assert.equal(top(home + "/login", ready, chooser), "block", "no CYFR's page in the chooser's view, its sign-in neither")
    assert.equal(top(LOOPBACK + "/", ready, chooser), "allow", "the chooser goes on to the device's pages")
  }
  for (const elsewhere of ["https://evil.example/", "http://127.0.0.1:7341/", "http://localhost:7340/", "file:///etc/passwd",
    "javascript:alert(1)", "data:text/html,x", home.replace("https", "http") + "/", "not a url"]) {
    assert.equal(top(elsewhere, ready), "block", elsewhere)
  }
})

test("no content window and no frame loads the rail's or Update CYFR's pages or presses, however spelled", () => {
  for (const own of ["/rail/", "/rail/update", "/update/", "/update/#read=t", "/update/start?offer=1", "/update/close", "/update/read",
    "/%75pdate/start?offer=1", "/update%2Fstart?offer=1"]) {
    for (const state of [before, ready, linux]) {
      assert.equal(top(LOOPBACK + own, state, LOOPBACK + "/"), "block", own)
      assert.equal(frame(LOOPBACK + own, state), "block", own)
    }
  }
})

test("a press on the rail's foot opens Update CYFR; Update CYFR's presses name an offer by its number, or close it", () => {
  assert.deepEqual(railPress(LOOPBACK + "/rail/update"), {act: "update"})
  for (const no of ["/rail/update?x=1", "/rail/update#x", "/rail/updates"]) assert.equal(railPress(LOOPBACK + no), null, no)
  assert.deepEqual(updatePress(LOOPBACK + "/update/start?offer=4"), {act: "start", offer: 4})
  assert.deepEqual(updatePress(LOOPBACK + "/update/close"), {act: "close"})
  for (const no of ["/update/start", "/update/start?offer=0", "/update/start?offer=04", "/update/start?offer=-1", "/update/start?offer=1.5",
    "/update/start?offer=4&offer=5", "/update/start?offer=4&target=9.9.9", "/update/start?offer=99999999999999999",
    "/update/start?offer=4#x", "/update/close?x=1", "/update/", "/update/read"]) {
    assert.equal(updatePress(LOOPBACK + no), null, no)
  }
  assert.equal(updatePress("http://127.0.0.1:7341/update/start?offer=4"), null, "another port")
  assert.equal(updatePress("http://user@127.0.0.1:7340/update/start?offer=4"), null, "with a user")
})

test("only the content window's top frame, showing the selected CYFR's page, hops, to the sign-in route and the page that makes an account alone", () => {
  assert.equal(top(account + "/account/sign#x", ready), "hop")
  assert.equal(top(account + "/account/new#x", ready), "hop")
  for (const [showing, asker, why] of [[home + "/setup", "none", "asked by no frame"], [LOOPBACK + "/bootstrap/", "top", "from the device's pages"],
    ["https://evil.example/", "top", "from another page"]]) {
    assert.equal(top(account + "/account/new#x", ready, showing, asker), "block", `the page that makes an account, ${why}`)
  }
  assert.equal(top(account + "/account/recover#x", ready), "block", "recovery is reached inside the account window")
  assert.equal(top(account + "/account/sign#x", ready, home + "/login", "none"), "block", "asked by no frame")
  assert.equal(top(account + "/account/sign#x", linux), "block", "no account road on Linux")
  assert.equal(top(account + "/account/sign#x", ready, LOOPBACK + "/bootstrap/"), "block", "from the device's pages")
  assert.equal(top(account + "/account/sign#x", ready, "https://evil.example/"), "block", "from another page")
})

test("a CYFR and its account service at one https origin: the account pages hop, never load as the CYFR's page", () => {
  const same = {home, account: home, accountRoad: true}
  assert.equal(top(home + "/account/sign#x", same), "hop")
  assert.equal(top(home + "/account/recover", same), "block")
  assert.equal(top(home + "/account/sign#x", {...same, accountRoad: false}), "block")
  assert.equal(top(home + "/threads", same), "allow")
})

test("a frame navigates itself or a frame inside it to what a frame may load, and never the top frame or another frame", () => {
  for (const url of [account + "/account/sign#x", home + "/threads", LOOPBACK + "/lock"]) {
    for (const asker of ["frame-inside", "frame-outside"]) {
      assert.equal(top(url, ready, home + "/", asker), "block", `${asker}: the top frame to ${url}`)
    }
  }
  assert.equal(frame(home + "/threads", ready, "frame-outside"), "block", "a sibling frame")
  assert.equal(frame(home + "/threads", ready, "frame-inside"), "allow", "itself, to an address a frame may load")
  assert.equal(frame(home + "/threads", ready, "top"), "allow", "the top frame's own frame")
  assert.equal(frame("https://evil.example/", ready, "frame-inside"), "block", "itself, to an address no frame loads")
})

test("a frame never hops and never loads a ceremony's route, by navigation or by redirect", () => {
  const same = {home, account: home, accountRoad: true}
  for (const state of [ready, same, linux]) {
    for (const route of ["/account/sign#x", "/account/new#x", "/account/recover"]) {
      assert.equal(frame(state.account + route, state), "block", `${state.account}${route}`)
    }
  }
  assert.equal(frame(home + "/threads", ready), "allow")
  assert.equal(frame("about:blank", ready), "allow")
  assert.equal(frame("https://evil.example/", ready), "block")
  assert.equal(frame(home + "/", before), "block")
})

test("a content page opens the device's confirmations in a window of their own, a confirmation hop, and nothing else", () => {
  assert.equal(contentOpen(LOOPBACK + "/confirm?ref=cfm_1", ready), "child")
  assert.equal(contentOpen(LOOPBACK + "/passkey?ref=pk_1", before), "child")
  assert.equal(contentOpen(LOOPBACK + "/unlock", ready), "deny")
  assert.equal(contentOpen(account + "/account/sign#x", ready), "hop")
  assert.equal(contentOpen(account + "/account/sign#x", linux), "deny")
  assert.equal(contentOpen(account + "/account/new#x", ready), "deny", "an account is made by a hop of the top frame alone")
  assert.equal(contentOpen(home + "/", ready), "deny")
  assert.equal(contentOpen("https://evil.example/", ready), "deny")
})

test("the device's own page opens its terms in the person's browser, the account service's own page too, and the app's other pages open none", () => {
  for (const state of [ready, linux]) {
    for (const by of [LOOPBACK + "/", LOOPBACK + "/unlock", LOOPBACK + "/setup"]) {
      assert.equal(contentOpen(account + "/legal/terms", state, by), "external", by)
      assert.equal(contentOpen("https://registry.example.com/terms", state, by), "external", by)
      for (const url of [home + "/", LOOPBACK + "/unlock", "javascript:alert(1)", "file:///etc/passwd", "http://localhost:9/", "https://ada:secret@example.org/"]) {
        assert.equal(contentOpen(url, state, by), "deny", `${by} ${url}`)
      }
    }
    for (const by of ["/bootstrap/", "/bootstrap/again", "/%62ootstrap/", "/rail/", "/update/"]) {
      assert.equal(contentOpen(account + "/legal/terms", state, LOOPBACK + by), "deny", by)
    }
  }
  assert.equal(contentOpen(account + "/legal/terms", before, LOOPBACK + "/"), "deny", "no CYFR open")
})

test("a web link the selected CYFR's own page opens goes to the person's browser, and no other address and no other page's", () => {
  const page = home + "/threads/thr_1"
  for (const state of [ready, linux]) {
    assert.equal(contentOpen("https://example.org/a?b=c#d", state, page), "external")
    assert.equal(contentOpen("http://example.org/", state, page), "external")
  }
  for (const url of ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "blob:https://example.org/1", "about:blank",
    "mailto:ada@example.org", "ftp://example.org/", "https://ada:secret@example.org/", "https://ada@example.org/",
    home + "/", home + "/threads", account + "/", account + "/account/new#x", LOOPBACK + "/", LOOPBACK + "/unlock", "not an address"]) {
    assert.notEqual(contentOpen(url, ready, page), "external", url)
  }
  for (const by of ["", LOOPBACK + "/bootstrap/#road=passkey", LOOPBACK + "/rail/", account + "/account/sign#x",
    "https://example.org/", "http://" + new URL(home).host + "/", "about:blank", "not an address"]) {
    assert.equal(contentOpen("https://example.org/", ready, by), "deny", `from ${by}`)
  }
  assert.equal(contentOpen("https://example.org/", before, page), "deny", "with no CYFR kept to")
  for (const url of ["http://localhost:7340/", "http://LOCALHOST./", "http://localhost:5432/", "http://a.localhost/",
    "http://h-abcdefghijklmnop.localhost:4000/", "http://127.0.0.1:7341/", "http://127.0.0.1./", "https://127.255.255.254:8443/",
    "http://127.1:7340/", "http://0x7f.0.0.1/", "http://0177.0.0.1/", "http://2130706433/", "http://[::1]:7340/",
    "http://[0:0:0:0:0:0:0:1]/", "http://[::ffff:127.0.0.1]/", "http://[::ffff:7fff:ffff]/", "http://0/", "http://0.0.0.0:7340/",
    "http://0x0/", "http://0.255.1.2/", "http://[::]/", "http://[0:0:0:0:0:0:0:0]:7340/", "http://[::ffff:0.0.0.0]/",
    "http://[::ffff:0.255.1.2]/"]) {
    assert.equal(contentOpen(url, ready, page), "deny", `this computer, at ${url}`)
  }
  assert.equal(contentOpen("https://128.0.0.1/", ready, page), "external", "an address beside loopback's")
  assert.equal(contentOpen("https://localhost.example.org/", ready, page), "external", "a name that only begins as localhost's")
  assert.equal(frame("https://example.org/", ready), "block", "a frame's navigation to it")
  assert.equal(top("https://example.org/", ready, page), "block", "the top frame's own navigation to it")
})

const hop = (request) => `${account}/account/sign#${fragment(request)}`

test("a hop carries a current sign-in or confirmation the selected CYFR issued for its own /login", () => {
  const now = 1790000000000
  let read = 0
  for (const [name, {request}] of Object.entries(signIn["requests"])) {
    const forHome = {...request, return: home + "/login"}
    if (request.purpose === "registry") {
      assert.equal(readHop(hop(forHome), ready, now), null, name)
      continue
    }
    read++
    const kind = request.purpose === "sign_in" ? "sign-in" : "confirmation"
    const other = kind === "sign-in" ? "confirmation" : "sign-in"
    assert.deepEqual(readHop(hop(forHome), ready, kind, now), forHome, name)
    assert.equal(readHop(hop(forHome), ready, other, now), null, `${name}, as a ${other}`)
    assert.equal(readHop(hop(request), ready, kind, now), null, `${name}, returning elsewhere`)
    assert.equal(readHop(hop(forHome), ready, kind, request.expires_at), null, `${name}, expired`)
    assert.equal(readHop(hop(forHome), {...ready, home: "https://bob.example"}, kind, now), null, `${name}, for another CYFR`)
    assert.equal(readHop(hop(forHome).replace(account, "https://evil.example"), ready, kind, now), null, `${name}, at another service`)
    assert.equal(readHop(hop(forHome).replace("/account/sign#", "/account/sign?x=1#"), ready, kind, now), null, `${name}, with a query`)
  }
  assert.ok(read > 0)
  assert.equal(readHop(`${account}/account/sign#${"A".repeat(signIn["max_fragment_bytes"] + 1)}`, ready, "sign-in", now), null)
  assert.equal(readHop(`${account}/account/sign#not-a-request`, ready, "sign-in", now), null)
})

// The page that makes an account, as a CYFR's Create your account sends
// the person there: the name it offers, then the sign-in's request.
const made = (request, name = "") => `${account}/account/new#name=${name}&request=${fragment(request)}`

test("a hop to the page that makes an account carries a current sign-in the selected CYFR issued for its own /login, read by the one reader", () => {
  const now = 1790000000000
  let read = 0
  for (const [name, {request}] of Object.entries(signIn["requests"])) {
    const forHome = {...request, return: home + "/login"}
    if (request.purpose !== "sign_in") {
      assert.equal(readHop(made(forHome), ready, "confirmation", now), null, `${name}: no confirmation makes an account`)
      continue
    }
    read++
    assert.deepEqual(readHop(made(forHome), ready, "sign-in", now), forHome, name)
    assert.deepEqual(readHop(made(forHome, "mira"), ready, "sign-in", now), forHome, `${name}, a name offered`)
    assert.equal(readHop(made(forHome), ready, "confirmation", now), null, `${name}, as a confirmation`)
    assert.equal(readHop(made(request), ready, "sign-in", now), null, `${name}, returning elsewhere`)
    assert.equal(readHop(made(forHome), ready, "sign-in", request.expires_at), null, `${name}, expired`)
    assert.equal(readHop(made(forHome), {...ready, home: "https://bob.example"}, "sign-in", now), null, `${name}, for another CYFR`)
    assert.equal(readHop(made(forHome).replace(account, "https://evil.example"), ready, "sign-in", now), null, `${name}, at another service`)
    assert.equal(readHop(made(forHome).replace("/account/new#", "/account/new?x=1#"), ready, "sign-in", now), null, `${name}, with a query`)
    assert.equal(readHop(made(forHome) + "&more=1", ready, "sign-in", now), null, `${name}, with another field`)
    assert.equal(readHop(made(forHome).replace("#name=&", "#"), ready, "sign-in", now), null, `${name}, with no name field`)
    assert.equal(readHop(`${account}/account/new#${fragment(forHome)}`, ready, "sign-in", now), null, `${name}, as the sign-in's fragment`)
  }
  assert.ok(read > 0)
})

test("the account window loads the sign-in page and the page that makes an account with a request the one reader reads for its ceremony, the recovery continuation, and returns only to the CYFR's /login", () => {
  const now = 1790000000000
  const signing = {...signIn["requests"]["sign_in"].request, return: home + "/login"}
  const confirming = {...signIn["requests"]["confirm"].request, return: home + "/login"}
  assert.equal(accountLoad(hop(signing), ready, "sign-in", now), "allow")
  assert.equal(accountLoad(made(signing), ready, "sign-in", now), "allow")
  assert.equal(accountLoad(hop(confirming), ready, "confirmation", now), "allow")
  // A page that takes a request, at any load of the window, whatever
  // ceremony it shows: with no request, an expired one or another CYFR's.
  for (const kind of ["sign-in", "confirmation", null]) {
    for (const [address, why] of [[account + "/account/new", "no request"], [account + "/account/sign", "no request"],
      [account + "/account/new#x", "no request read"], [made(signing).replace("/account/new", "/account/sign"), "not its page's fragment"],
      [made(signing), "expired", signing.expires_at], [hop(signing), "expired", signing.expires_at],
      [made({...signing, audience: "https://bob.example", return: "https://bob.example/login"}), "another CYFR's"],
      [hop({...confirming, audience: "https://bob.example", return: "https://bob.example/login"}), "another CYFR's"]]) {
      const at = why === "expired" ? signing.expires_at : now
      assert.equal(accountLoad(address, ready, kind, at), "block", `${kind}: ${why}: ${address.split("#")[0]}`)
    }
  }
  assert.equal(accountLoad(made(signing), ready, "confirmation", now), "block", "a confirmation makes no account")
  assert.equal(accountLoad(made(signing), ready, null, now), "block", "no ceremony")
  assert.equal(accountLoad(hop(signing), ready, "confirmation", now), "block", "a sign-in's request in a confirmation")
  assert.equal(accountLoad(account + "/account/recover", ready), "allow")
  assert.equal(accountLoad(home + "/login#answer", ready), "return")
  assert.equal(accountLoad(home + "/login?next=/x#answer", ready), "block")
  for (const elsewhere of [home + "/", home + "/threads", account + "/account/devices", account + "/account/add", account + "/", "https://idp.example/authorize"]) {
    assert.equal(accountLoad(elsewhere, ready, "sign-in", now), "block", elsewhere)
  }
  const same = {home: account, account, accountRoad: true}
  assert.equal(accountLoad(account + "/login#a", same), "return", "a CYFR at its account service's origin")
  assert.equal(accountLoad(account + "/", same), "block")
})

test("no page is granted a device, a capture or a credential", () => {
  for (const p of ["media", "display-capture", "geolocation", "notifications", "midi", "hid", "serial", "usb",
    "clipboard-read", "openExternal", "pointerLock", "keyboardLock", "idle-detection", "speaker-selection"]) {
    assert.equal(grants(p), false, p)
  }
  assert.equal(grants("clipboard-sanitized-write"), true)
})

// The chooser's code reader reads a CYFR's code with the camera: the one
// grant of a device, to the top frame of the document main loaded at the
// chooser's address, for video alone.
test("the camera goes to the chooser's code reader alone, for video alone", () => {
  const reader = {chooser: true, top: true, url: LOOPBACK + "/bootstrap/", media: ["video"]}
  assert.equal(grants("media", reader), true)
  assert.equal(grants("media", {...reader, url: LOOPBACK + "/bootstrap/#road=words&box=1"}), true, "whatever main's address says")
  for (const [why, over] of [
    ["the microphone", {media: ["audio"]}],
    ["the camera with the microphone", {media: ["video", "audio"]}],
    ["no kind named", {media: []}],
    ["a kind the engine could not say", {media: [undefined]}],
    ["a frame of it", {top: false}],
    ["another document at the chooser's address, which made it its own within itself", {chooser: false}],
    ["the device's pages, at the chooser's origin", {url: LOOPBACK + "/"}],
    ["another of cyfr's addresses", {url: LOOPBACK + "/bootstrap/connect"}],
    ["the rail", {url: LOOPBACK + "/rail/"}],
    ["a CYFR's page", {url: "https://cyfr.example.com/bootstrap/"}],
    ["another port of this computer", {url: "http://127.0.0.1:7341/bootstrap/"}],
    ["no address", {url: ""}]
  ]) {
    assert.equal(grants("media", {...reader, ...over}), false, why)
  }
  assert.equal(grants("media"), false, "nothing known of the asker")
  for (const p of ["display-capture", "geolocation", "notifications", "midi", "hid", "serial", "usb", "clipboard-read", "idle-detection"]) {
    assert.equal(grants(p, reader), false, `${p} to the chooser`)
  }
})

test("content documents deny both passkey calls and workers, keeping their own policies", () => {
  const got = documentHeaders("content", "mainFrame", {
    "permissions-policy": ["camera=(), publickey-credentials-get=(self)"],
    "Content-Security-Policy": ["default-src 'self'"],
    "X-Frame-Options": ["DENY"]
  })
  assert.deepEqual(got["Permissions-Policy"], ["camera=(), publickey-credentials-get=(), publickey-credentials-create=()"])
  assert.deepEqual(got["Content-Security-Policy"], ["default-src 'self'", "worker-src 'none'"])
  assert.deepEqual(got["X-Frame-Options"], ["DENY"])
  assert.ok(!("permissions-policy" in got))
  const frame = documentHeaders("content", "subFrame", {})
  assert.deepEqual(frame["Permissions-Policy"], ["publickey-credentials-get=(), publickey-credentials-create=()"])
  // A tincture frame's document as Prism sends it keeps every grant, its
  // pointer lock among them: the app adds the two denials and nothing more.
  const tincture = documentHeaders("content", "subFrame", {
    "Content-Security-Policy": ["sandbox allow-scripts allow-pointer-lock; default-src 'none'"],
    "Permissions-Policy": ["fullscreen=(self)"]
  })
  assert.deepEqual(tincture["Content-Security-Policy"], ["sandbox allow-scripts allow-pointer-lock; default-src 'none'", "worker-src 'none'"])
  assert.deepEqual(tincture["Permissions-Policy"], ["fullscreen=(self), publickey-credentials-get=(), publickey-credentials-create=()"])
  const script = {"Content-Type": ["text/javascript"]}
  assert.equal(documentHeaders("content", "script", script), script)
})

test("a response to a content page that is gone sets no cookie, and a page's own keeps what it sets", () => {
  for (const type of ["mainFrame", "subFrame", "xhr"]) {
    const sent = () => ({"set-cookie": ["a=1"], "Set-Cookie": ["b=2"], "Content-Type": ["text/html"]})
    const gone = documentHeaders("content", type, sent(), {pageGone: true})
    assert.deepEqual(Object.keys(gone).filter((k) => k.toLowerCase() === "set-cookie"), [], type)
    assert.deepEqual(gone["Content-Type"], ["text/html"], type)
    assert.deepEqual(documentHeaders("content", type, sent(), {pageGone: false})["set-cookie"], ["a=1"], type)
  }
  assert.deepEqual(documentHeaders("account", "xhr", {"set-cookie": ["a=1"]}, {pageGone: true})["set-cookie"], ["a=1"],
    "the account service's storage is not the content's")
})

test("the account window's document frames nothing, keeping its own policies, whichever response it is made of", () => {
  // The account pages' service worker fetches a page as an xhr and answers
  // the next visit's document with that response, or with its kept copy.
  for (const resourceType of ["mainFrame", "subFrame", "xhr", "other"]) {
    const got = documentHeaders("account", resourceType, {"Content-Security-Policy": ["script-src 'self'"]})
    assert.deepEqual(got["Content-Security-Policy"], ["script-src 'self'", "frame-src 'none'", "worker-src 'none'"], resourceType)
    assert.ok(!("Permissions-Policy" in got), resourceType)
  }
})

test("the app takes the screen's project, --quit and --updated, and refuses every other switch, a route's and a folder's among them", () => {
  assert.deepEqual(SWITCHES, ["screen-project", "quit", "updated"])
  assert.equal(unlistedSwitch(["--quit"], "linux"), null)
  assert.equal(unlistedSwitch(["--updated"], "linux"), null)
  assert.equal(unlistedSwitch(["--screen-project=/home/ana/cyfr"], "linux"), null)
  assert.equal(unlistedSwitch([], "linux"), null)
  assert.equal(unlistedSwitch(["https://cyfr.example.com"], "linux"), null, "an address is no switch")
  for (const [args, platform, name] of [
    [["--ignore-certificate-errors"], "linux", "ignore-certificate-errors"],
    [["--enable-logging=stderr"], "linux", "enable-logging"],
    [["--remote-debugging-port=9222"], "darwin", "remote-debugging-port"],
    [["-no-sandbox"], "linux", "no-sandbox"],
    [["--Inspect"], "linux", "inspect"],
    [["/inspect"], "win32", "inspect"],
    [["--proxy-server=socks5://127.0.0.1:1055"], "linux", "proxy-server"],
    [["--host-resolver-rules=MAP * ~NOTFOUND"], "linux", "host-resolver-rules"],
    [["--user-data-dir=/tmp/x"], "linux", "user-data-dir"],
    [["--setup-project=/home/ana/setup-here"], "linux", "setup-project"],
    [["--setup-project=C:\\Users\\ana\\cyfr"], "win32", "setup-project"]
  ]) {
    assert.equal(unlistedSwitch(args, platform), name, args.join(" "))
  }
  assert.equal(unlistedSwitch(["--", "--no-sandbox"], "linux"), null, "after --, no switch")
})

test("only --screen-project makes the app a screen, and only for a project it names explicitly", () => {
  assert.equal(screenProject(false, "", "linux"), "", "no switch, no screen")
  assert.equal(screenProject(true, "/home/ana/cyfr", "linux"), "/home/ana/cyfr")
  for (const value of ["", "cyfr", "./cyfr", "~/cyfr", "/home/ana/../bob/cyfr", "/home/ana/./cyfr"]) {
    assert.equal(screenProject(true, value, "linux"), null, `--screen-project=${value}`)
  }
  for (const platform of ["darwin", "win32"]) assert.equal(screenProject(true, "/home/ana/cyfr", platform), null, platform)
})

test("home names a CYFR and an https account service", () => {
  assert.equal(homeMessage({home, account}), true)
  assert.equal(homeMessage({home, account: "http://accounts.example.com"}), false)
  assert.equal(homeMessage({home: "javascript:x", account}), false)
  assert.equal(relyingParty("https://accounts.example.com:8443"), "accounts.example.com")
})

test("nothing the app prints carries an address's fragment or query, or a path's credential", () => {
  const MARK = "marker'in)it"
  for (const line of [
    `Failed to load URL: https://x.test/auth/passkey/complete#${MARK} with error: ERR_EMPTY_RESPONSE`,
    `Failed to load URL: https://x.test/auth/passkey/complete/${MARK} with error: ERR_EMPTY_RESPONSE`,
    `Failed to load URL: https://x.test/?q=${MARK} with error: ERR_NETWORK_CHANGED`,
    `Failed to load URL: http://127.0.0.1:7340/bootstrap/#token=${MARK} with error: ERR_FAILED`,
    `Error: Get "https://x.test/login?t=${MARK}": EOF`,
    `https://x.test did not answer as a CYFR (wss://x.test/live?t=${MARK}).`,
    `https://user:${MARK}@x.test/p`, `POST /confirm?ref=${MARK}`, `(/login#${MARK})`, `data:text/html,${MARK}`,
    `two https://a.test/#${MARK} and https://b.test/#${MARK}`
  ]) assert.ok(!printed(line).includes("marker"), printed(line))
})

test("what the app prints keeps what is no address's fragment, query or credential", () => {
  for (const line of ["cyfr ended: another program holds 127.0.0.1:7340: close the app using port 7340, then open CYFR again",
    "home: https://cyfr.example.com", "refused: --inspect is not taken", "cannot open /opt/cyfr/resources/cyfr: no such file"]) {
    assert.equal(printed(line), line)
  }
  assert.equal(printed("Failed to load URL: https://x.test:8443/threads#t with error: ERR_FAILED"),
    "Failed to load URL: https://x.test:8443 with error: ERR_FAILED")
})

test("main takes a home's account service by the rule cyfr holds", () => {
  assert.ok(processes.account_services.length > 0)
  for (const s of processes.account_services) assert.equal(homeMessage({home: s.home, account: s.account}), s.accepted, s.name)
})

test("a local CYFR's own pages load at its private address, and nothing else of this computer loads", () => {
  const origin = "http://h-xeypbemm44chehc5.localhost:4000"
  const local = {home: origin, account: "https://cyfr.run", accountRoad: true}
  assert.equal(top(origin + "/threads", local, LOOPBACK + "/"), "allow")
  assert.equal(top(origin + "/account/new#x", local, origin + "/login"), "allow", "the CYFR's own page")
  for (const elsewhere of ["http://h-xeypbemm44chehc5.localhost:4100/", "http://localhost:4000/", "http://127.0.0.1:4000/", "http://h-xeypbemm44chehc5.localhost:4100/account/sign"]) {
    assert.equal(top(elsewhere, local, origin + "/login"), "block", elsewhere)
    assert.equal(accountLoad(elsewhere, local), "block", elsewhere)
  }
})

test("main reads a CYFR's address and its account service's by the one grammar every side reads", () => {
  const addresses = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/addresses.json", import.meta.url))).addresses
  assert.ok(addresses.length > 0)
  for (const a of addresses) {
    assert.equal(homeMessage({home: a.value, account: "https://cyfr.run"}), a.home, a.value)
    if (a.value.startsWith("https://")) assert.equal(homeMessage({home: "https://cyfr.example.com", account: a.value}), a.home, a.value)
  }
})
