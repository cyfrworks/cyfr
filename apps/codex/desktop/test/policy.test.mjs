// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {
  APP_AGENT, LOOPBACK, ONE_STEP, SWITCHES, accountDone, accountLoad, accountOpens, confirmationShown, contentNavigation, contentOpen, documentHeaders, grants, homeMessage,
  isName, oneStepPage, ordinaryConfirmation, printed, railPress, screenProject, unlistedSwitch, updatePress
} from "../src/policy.js"

const signIn = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/app_sign_in.json", import.meta.url)))
const home = "https://cyfr.example.com"
const account = "https://accounts.example.com"
const ready = {home}
const before = {home: ""}

// A navigation of a content window's top frame from `from`, or of a frame.
const top = (url, state, showing = home + "/login", asker = "top") => contentNavigation({url, target: "top", asker, showing}, state)
const frame = (url, state, asker = "frame-inside") => contentNavigation({url, target: "frame", asker, showing: home + "/"}, state)

test("a content window loads the device's pages, then the selected CYFR, and nothing else", () => {
  assert.equal(top(LOOPBACK + "/bootstrap/", before, ""), "block", "the chooser is main's alone to load")
  assert.equal(top(LOOPBACK + "/", before, ""), "allow", "the device's pages")
  assert.equal(top(home + "/", before), "block", "the CYFR before main keeps to it")
  assert.equal(top(home + "/threads?x=1", ready), "allow")
  for (const page of ["/account/add", "/account/recover", "/account/sign", "/account/new"]) {
    for (const state of [before, ready]) assert.equal(top(account + page + "#x", state), "block", `the account service's ${page}`)
  }
  for (const chooser of [LOOPBACK + "/bootstrap/", LOOPBACK + "/bootstrap/#token=t&on=app"]) {
    assert.equal(top(home + "/login", ready, chooser), "block", "no CYFR's page in the chooser's view, its sign-in neither")
    assert.equal(top(LOOPBACK + "/", ready, chooser), "allow", "the chooser goes on to the device's pages")
  }
  for (const elsewhere of ["https://evil.example/", "http://127.0.0.1:7341/", "http://localhost:7340/", "file:///etc/passwd",
    "javascript:alert(1)", "data:text/html,x", home.replace("https", "http") + "/", "not a url"]) {
    assert.equal(top(elsewhere, ready), "block", elsewhere)
  }
})

test("no content window and no frame loads the rail's or the update's card's pages or presses, however spelled", () => {
  for (const own of ["/rail/", "/rail/update?step=app", "/update/", "/update/press?step=app", "/update/#read=t", "/update/start?offer=1", "/update/close", "/update/read",
    "/%75pdate/start?offer=1", "/update%2Fstart?offer=1"]) {
    for (const state of [before, ready]) {
      assert.equal(top(LOOPBACK + own, state, LOOPBACK + "/"), "block", own)
      assert.equal(frame(LOOPBACK + own, state), "block", own)
    }
  }
})

test("a press on the rail names an update's step, signs out, or opens the person's menu under their name; the update's card names its question by its number, a step, or its own height, or closes", () => {
  for (const step of ["app", "stack", "check"]) {
    assert.deepEqual(railPress(`${LOOPBACK}/rail/update?step=${step}`), {act: "update", step})
    assert.deepEqual(updatePress(`${LOOPBACK}/update/press?step=${step}`), {act: "press", step})
  }
  for (const no of ["", "?step=", "?step=both", "?step=app&x=1", "?step=app&step=stack", "?step=app#x"]) {
    assert.equal(railPress(LOOPBACK + "/rail/update" + no), null, no)
    assert.equal(updatePress(LOOPBACK + "/update/press" + no), null, no)
  }
  assert.deepEqual(updatePress(LOOPBACK + "/update/size?height=140&at=person&keys=1"), {act: "size", height: 140, at: "person", keys: true})
  for (const no of ["?height=0&at=control&keys=0", "?height=99999&at=control&keys=0", "?height=9&at=there&keys=0", "?height=9&at=control&keys=2", "?height=9&at=control"]) {
    assert.equal(updatePress(LOOPBACK + "/update/size" + no), null, no)
  }
  for (const act of ["signout", "connect"]) {
    assert.deepEqual(railPress(LOOPBACK + "/rail/" + act), {act})
    for (const no of [`/rail/${act}?x=1`, `/rail/${act}#x`, `/rail/${act}s`]) assert.equal(railPress(LOOPBACK + no), null, no)
  }
  assert.equal(railPress(LOOPBACK + "/rail/setup"), null, "Set up is the Connect page's own")
  assert.deepEqual(railPress(LOOPBACK + "/rail/account?name=%40ada"), {act: "account", name: "@ada"})
  for (const no of ["/rail/account", "/rail/account?name=", "/rail/account?name=%40ada&x=1", "/rail/account?name=%20%40ada", "/rail/account?name=%40ada#x"]) {
    assert.equal(railPress(LOOPBACK + no), null, no)
  }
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

// What a row shows is no name a person gave only: a folder's own name is
// longer than one of those may be.
test("a row's menu is one CYFR, with what its row calls it, however long, and is none without", () => {
  const at = (more) => `${LOOPBACK}/rail/menu?cyfr=${encodeURIComponent(home)}${more}`
  assert.deepEqual(railPress(at("&name=" + encodeURIComponent("Una's"))), {act: "menu", home, name: "Una's"})
  assert.deepEqual(railPress(at("&name=" + "x".repeat(41))), {act: "menu", home, name: "x".repeat(41)})
  for (const no of [at(""), at("&name="), at("&x=1"), at("&name=Una&name=Bob"), at("&name=Una&x=1"), at("&name=Una").replace(encodeURIComponent(home), "nonsense")]) {
    assert.equal(railPress(no), null, no)
  }
})

test("a row's new name is one CYFR and one name, 1 to 40 characters on one line with no space at either end", () => {
  const at = (name, more = "") => `${LOOPBACK}/rail/name?cyfr=${encodeURIComponent(home)}&name=${encodeURIComponent(name)}${more}`
  for (const name of ["Bob", "Bob's office, 2nd floor", "x".repeat(40), "\u{1F600}".repeat(40), "野"]) {
    assert.equal(isName(name), true, name)
    assert.deepEqual(railPress(at(name)), {act: "name", home, name}, name)
  }
  for (const name of ["", " ", " Bob", "Bob ", "a\nb", "a\tb", "a\u0000b", "x".repeat(41), "\u{1F600}".repeat(41)]) {
    assert.equal(isName(name), false, JSON.stringify(name))
    assert.equal(railPress(at(name)), null, JSON.stringify(name))
  }
  for (const no of [undefined, null, 4, "\ud800"]) assert.equal(isName(no), false)
  for (const no of [at("Bob", "&x=1"), at("Bob", "&name=Ann"), at("Bob", "#x"), at("Bob").replace("/rail/name", "/rail/select"),
    `${LOOPBACK}/rail/name?name=Bob&cyfr=${encodeURIComponent(home)}`, at("Bob").replace(encodeURIComponent(home), "nonsense"),
    at("Bob").replace(LOOPBACK, "http://127.0.0.1:7341")]) {
    assert.equal(railPress(no), null, no)
  }
})

test("a frame navigates itself or a frame inside it to what a frame may load, and never the top frame or another frame", () => {
  for (const url of [account + "/account/add#x", home + "/threads", LOOPBACK + "/lock"]) {
    for (const asker of ["frame-inside", "frame-outside"]) {
      assert.equal(top(url, ready, home + "/", asker), "block", `${asker}: the top frame to ${url}`)
    }
  }
  assert.equal(frame(home + "/threads", ready, "frame-outside"), "block", "a sibling frame")
  assert.equal(frame(home + "/threads", ready, "frame-inside"), "allow", "itself, to an address a frame may load")
  assert.equal(frame(home + "/threads", ready, "top"), "allow", "the top frame's own frame")
  assert.equal(frame("about:blank", ready), "allow")
  assert.equal(frame("https://evil.example/", ready, "frame-inside"), "block", "itself, to an address no frame loads")
  assert.equal(frame(home + "/", before), "block", "the CYFR before main keeps to it")
  for (const page of ["/account/add#x", "/account/recover#x", "/account/sign#x", "/account/new#x"]) {
    assert.equal(frame(account + page, ready), "block", `the account service's ${page}`)
  }
})

test("a content page opens the device's confirmations in a window of their own, and nothing else", () => {
  assert.equal(contentOpen(LOOPBACK + "/confirm?ref=cfm_1", ready), "child")
  assert.equal(contentOpen(LOOPBACK + "/confirm?ref=cfm_1&one=1", ready), "child")
  assert.equal(contentOpen(LOOPBACK + "/passkey?ref=pk_1", before), "child")
  assert.equal(contentOpen(LOOPBACK + "/unlock", ready), "deny")
  for (const page of ["/account/add#x", "/account/recover#x", "/account/sign#x"]) assert.equal(contentOpen(account + page, ready), "deny", page)
  assert.equal(contentOpen(home + "/", ready), "deny")
  assert.equal(contentOpen("https://evil.example/", ready), "deny")
})

test("the device's own page, the sign-in's among them, opens its terms in the person's browser, and the app's other pages open none", () => {
  for (const state of [ready, before]) {
    for (const by of [LOOPBACK + "/", LOOPBACK + "/unlock", LOOPBACK + "/setup"]) {
      assert.equal(contentOpen(account + "/legal/terms", state, by), "external", by)
      assert.equal(contentOpen("https://registry.example.com/terms", state, by), "external", by)
      for (const url of [LOOPBACK + "/unlock", "javascript:alert(1)", "file:///etc/passwd", "http://localhost:9/", "https://ada:secret@example.org/"]) {
        assert.equal(contentOpen(url, state, by), "deny", `${by} ${url}`)
      }
    }
    for (const by of ["/bootstrap/", "/bootstrap/again", "/%62ootstrap/", "/rail/", "/update/"]) {
      assert.equal(contentOpen(account + "/legal/terms", state, LOOPBACK + by), "deny", by)
    }
  }
  assert.equal(contentOpen(home + "/", ready, LOOPBACK + "/"), "deny", "the CYFR's own page, with it open")
})

test("a web link the selected CYFR's own page opens goes to the person's browser, and no other address and no other page's", () => {
  const page = home + "/threads/thr_1"
  assert.equal(contentOpen("https://example.org/a?b=c#d", ready, page), "external")
  assert.equal(contentOpen("http://example.org/", ready, page), "external")
  assert.equal(contentOpen(account + "/account/devices", ready, page), "external", "the account service's page, which Settings links to")
  for (const url of ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "blob:https://example.org/1", "about:blank",
    "mailto:ada@example.org", "ftp://example.org/", "https://ada:secret@example.org/", "https://ada@example.org/",
    home + "/", home + "/threads", LOOPBACK + "/", LOOPBACK + "/unlock", "not an address"]) {
    assert.notEqual(contentOpen(url, ready, page), "external", url)
  }
  for (const by of ["", LOOPBACK + "/bootstrap/#on=app", LOOPBACK + "/rail/", account + "/account/sign#x",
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

// The passkey page's addresses, as the app composes them and as its page
// ends (tests/fixtures/app_sign_in.json).
const PAGE = "/account/add"
const at = (page, fragment) => `${account}${page}#${fragment}`

test("cyfr has the passkey's page opened at the account service's page that takes a passkey alone, with the app's fragment for one attempt", () => {
  assert.ok(signIn.opens.length > 0)
  for (const {name, fragment} of signIn.opens) {
    assert.equal(accountOpens(at(PAGE, fragment)), true, name)
    for (const [why, url] of Object.entries({
      "the recovery page": at("/account/recover", fragment),
      "plain http": at(PAGE, fragment).replace("https:", "http:"), "another page": at("/account/sign", fragment), "a page under it": at("/account/add/x", fragment),
      "a query": `${account}/account/add?x=1#${fragment}`, "a user name": at(PAGE, fragment).replace("https://", "https://ada@"),
      "no fragment": account + PAGE, "a fragment with something before the app's": at(PAGE, "x=1&" + fragment), "no address": fragment
    })) {
      assert.equal(accountOpens(url), false, `${why}: ${name}`)
    }
  }
  const [none] = signIn.refused_opens
  assert.equal(accountOpens(at(PAGE, none.fragment)), false, none.name)
  assert.equal(accountOpens(at(PAGE, signIn.dones[0].fragment)), false, "a page's answer")
  assert.equal(accountOpens(at(PAGE, signIn.nones[0].fragment)), false, "a page's ending with no passkey")
})

test("the passkey's page loads the fragment it was opened with at that page, and no other address", () => {
  for (const {name, fragment} of signIn.opens) {
    const others = signIn.opens.filter((o) => o.fragment !== fragment).map((o) => o.fragment)
    const opened = at(PAGE, fragment)
    assert.equal(accountLoad(opened, opened), true, name)
    for (const other of [...others, fragment + "&x=1", "app=1", ...signIn.dones.map((d) => d.fragment), ...signIn.nones.map((d) => d.fragment)]) {
      assert.equal(accountLoad(at(PAGE, other), opened), false, `another fragment: ${other}`)
    }
    for (const url of [account + PAGE, at("/account/recover", fragment), at("/account/sign", fragment), at("/account/devices", fragment), at("/", fragment),
      at(PAGE + "/x", fragment), `${account}${PAGE}?x=1#${fragment}`, opened.replace(account, "https://evil.example"), opened.replace(account, account + ":8443"),
      opened.replace("https:", "http:"), opened.replace("https://", "https://ada@"), opened.replace("https://", "https://:secret@"), home + "/", LOOPBACK + "/", "about:blank",
      "data:text/html,x", "not an address"]) {
      assert.equal(accountLoad(url, opened), false, url)
    }
  }
})

test("the passkey's page ends at done or none, the whole fragment, at the service it was opened at and no other address", () => {
  assert.ok(signIn.dones.length > 0 && signIn.nones.length > 0)
  const opened = at(PAGE, signIn.opens[0].fragment)
  for (const {name, fragment} of [...signIn.dones, ...signIn.nones]) {
    assert.equal(accountDone(at(PAGE, fragment), opened), fragment, name)
    for (const url of [at(PAGE, fragment).replace(account, "https://evil.example"), at("/account/recover", fragment), at("/account/sign", fragment),
      `${account}/account/add?x=1#${fragment}`, at(PAGE, fragment).replace("https:", "http:"), at(PAGE, fragment).replace("https://", "https://ada@"),
      at(PAGE, "x=1&" + fragment), account + PAGE, "not an address"]) {
      assert.equal(accountDone(url, opened), null, url)
    }
  }
  for (const not of ["none", "nonesuch&attempt=x", "noneattempt=x"]) assert.equal(accountDone(at(PAGE, not), opened), null, not)
  assert.equal(accountDone(opened, opened), null, "its own address")
})

test("the app's name in the passkey page's user agent is the one product the account pages know it by", () => {
  const agent = signIn.user_agents.find((u) => u.app).user_agent
  assert.deepEqual(agent.split(" ").filter((product) => product.startsWith("CYFR-App")), [APP_AGENT])
  for (const u of signIn.user_agents) assert.equal(u.user_agent.split(" ").includes(APP_AGENT), u.app, u.name)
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
  assert.equal(grants("media", {...reader, url: LOOPBACK + "/bootstrap/#on=box"}), true, "whatever main's address says")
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

test("the passkey page's document frames nothing, keeping its own policies, whichever response it is made of", () => {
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

test("home names a CYFR's origin", () => {
  assert.equal(homeMessage({home}), true)
  for (const no of ["javascript:x", home + "/", "cyfr.example.com", undefined]) assert.equal(homeMessage({home: no}), false, String(no))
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

test("a local CYFR's own pages load at its private address, and nothing else of this computer loads", () => {
  const origin = "http://h-xeypbemm44chehc5.localhost:4000"
  const local = {home: origin}
  assert.equal(top(origin + "/threads", local, LOOPBACK + "/"), "allow")
  assert.equal(top(origin + "/account/new#x", local, origin + "/login"), "allow", "the CYFR's own page")
  for (const elsewhere of ["http://h-xeypbemm44chehc5.localhost:4100/", "http://localhost:4000/", "http://127.0.0.1:4000/", "http://h-xeypbemm44chehc5.localhost:4100/account/sign"]) {
    assert.equal(top(elsewhere, local, origin + "/login"), "block", elsewhere)
    assert.equal(accountLoad(elsewhere, at(PAGE, signIn.opens[0].fragment)), false, elsewhere)
  }
})

test("main reads a CYFR's address by the one grammar every side reads", () => {
  const addresses = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/addresses.json", import.meta.url))).addresses
  assert.ok(addresses.length > 0)
  for (const a of addresses) assert.equal(homeMessage({home: a.value}), a.home, a.value)
})

// A confirmation's one step is the fixture's (tests/fixtures/device_unlock.json,
// exchange.shell.confirm.one_step): its window is made hidden, and shown
// once its page is any but the one step's; every other window shows at once.
test("a confirmation's one step keeps its window hidden while its page is the one step's", () => {
  const unlock = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/device_unlock.json", import.meta.url)))
  const one = unlock.exchange.shell.confirm.one_step
  assert.deepEqual(ONE_STEP, {query: one.query, value: one.value, title: one.title})
  assert.equal(confirmationShown(`${LOOPBACK}/confirm?ref=cnr_a&${one.query}=${one.value}`), false)
  for (const shown of [`${LOOPBACK}/confirm?ref=cnr_a`, `${LOOPBACK}/confirm?ref=cnr_a&${one.query}=0`,
    `${LOOPBACK}/passkey?ref=pk_1&${one.query}=${one.value}`, `https://elsewhere.example/confirm?ref=cnr_a&${one.query}=${one.value}`]) {
    assert.equal(confirmationShown(shown), true, shown)
  }
  assert.equal(oneStepPage(one.title), true)
  assert.equal(oneStepPage("CYFR"), false)
  // A one step whose page did not load is shown as the ordinary page of the
  // same record; nothing but the device's own confirmation page is one.
  assert.equal(ordinaryConfirmation(`${LOOPBACK}/confirm?ref=cnr_a&${one.query}=${one.value}`), `${LOOPBACK}/confirm?ref=cnr_a`)
  assert.equal(confirmationShown(ordinaryConfirmation(`${LOOPBACK}/confirm?ref=cnr_a&${one.query}=${one.value}`)), true)
  assert.equal(ordinaryConfirmation(`${LOOPBACK}/passkey?ref=pk_1`), null)
  assert.equal(ordinaryConfirmation("https://elsewhere.example/confirm?ref=cnr_a&one=1"), null)
})
