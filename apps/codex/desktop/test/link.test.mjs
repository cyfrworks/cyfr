// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A CYFR cyfr reaches by its link (src/states.js, src/policy.js): the
// engine's route to its private address, given to the content's session
// as the CYFR is proposed and to every content session made while main
// keeps to it, and its invitation's code, which opens its invitation page
// on the passkey road alone.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {homeMessage, linkRoute, privateAddress} from "../src/policy.js"
import {initial, routeOf, step} from "../src/states.js"

const READY = "http://127.0.0.1:7340/bootstrap/#token=dG9rZW4"
const RAIL = "http://127.0.0.1:7340/rail/#read=cmVhZA"
const UPDATE = "http://127.0.0.1:7340/update/#read=cmVhZA"
const ready = {type: "ready", url: READY, message: {type: "ready", url: READY, rail: RAIL, update: UPDATE}}
const LINKED = "http://h-xeypbemm44chehc5.localhost:4000"
const ACCOUNT = "https://cyfr.run"
const PROXY = "socks5://127.0.0.1:41234"
const CODE = "ERLG3SlV6B15nuMvUVF4AoIyZsTSq6JI9Kbdae8H9A0"
const home = (over = {}, attempt = 1) => ({type: "home", message: {type: "home", home: LINKED, account: ACCOUNT, attempt, proxy: PROXY, ...over}})
const opened = (attempt = 1) => ({type: "opened", home: LINKED, message: {type: "opened", home: LINKED, attempt}})
const locked = (h = "") => ({type: "locked", message: h ? {type: "locked", home: h, account: ACCOUNT} : {type: "locked"}})
const forgot = {type: "forgot", cleared: true}

function run(events, accountRoad = false, screen = "") {
  let s = initial(accountRoad, screen)
  const effects = []
  for (const e of events) {
    const next = step(s, e)
    s = next.state
    effects.push(...next.do)
  }
  return {s, effects}
}

test("the route is the proxy alone, the engine's loopback bypass taken away and cyfr's own pages bypassed again", () => {
  assert.deepEqual(linkRoute(PROXY), {mode: "fixed_servers", proxyRules: PROXY, proxyBypassRules: "<-loopback>,127.0.0.1:7340"})
})

test("off the passkey road the content's session takes a proposed CYFR's route before main answers, and its own setting back once main keeps to none with one", () => {
  const proposed = run([ready, home()])
  const kinds = proposed.effects.map((e) => Object.keys(e)[0])
  assert.deepEqual(proposed.effects.filter((e) => e.route), [{route: {proxy: PROXY}}])
  assert.ok(kinds.indexOf("route") < kinds.indexOf("send"), "routed before home-ready")
  assert.equal(routeOf(proposed.s), PROXY)
  const open = run([ready, home(), opened()])
  assert.deepEqual([routeOf(open.s), open.effects.filter((e) => e.route).length], [PROXY, 1], "open: given once")
  const kept = run([ready, home(), opened(), locked(LINKED), forgot])
  assert.deepEqual([kept.s.name, routeOf(kept.s), kept.effects.filter((e) => e.route).length], ["open", PROXY, 1], "a lock that keeps to it")
  for (const [end, events] of Object.entries({
    "a lock that keeps to none": [ready, home(), opened(), locked(), forgot],
    "a lock while proposed": [ready, home(), locked(), forgot],
    "a newer proposal with none": [ready, home(), home({home: "https://cyfr.example.com", proxy: undefined}, 2)]
  })) {
    const {s, effects} = run(events)
    assert.equal(routeOf(s), "", end)
    assert.deepEqual(effects.filter((e) => e.route), [{route: {proxy: PROXY}}, {route: {proxy: ""}}], `${end}: given back`)
  }
  const plain = run([ready, home({home: "https://cyfr.example.com", proxy: undefined})])
  assert.equal(plain.effects.some((e) => e.route), false, "a CYFR elsewhere has no route")
  assert.equal(routeOf(plain.s), "")
})

test("on the passkey road memory's session takes no route: the CYFR's kept session alone takes it, as it is made", () => {
  for (const events of [[ready, home()], [ready, home(), opened()], [ready, home(), locked(), forgot]]) {
    assert.equal(run(events, true).effects.some((e) => e.route), false, `${events.length} events`)
  }
  assert.equal(routeOf(run([ready, home(), opened()], true).s), PROXY, "open: its sessions made now take it")
})

test("a route that cannot be given locks, its chooser saying why; a stale one changes nothing", () => {
  for (const road of [false, true]) {
    for (const events of [[ready, home()], [ready, home(), opened()]]) {
      const {s, effects} = run([...events, {type: "unrouted"}], road)
      assert.equal(s.name, "locking", `road ${road}, ${events.length} events`)
      assert.ok(s.notices.includes("unrouted"))
      assert.ok(effects.some((e) => e.close) && effects.some((e) => e.send?.type === "lock"))
    }
  }
  const none = run([ready, home({home: "https://cyfr.example.com", proxy: undefined}), {type: "unrouted"}])
  assert.equal(none.s.name, "proposed", "no route, nothing to refuse")
})

// The private addresses the link's one definition gives (internal/link
// name.go, tests/fixtures/link.json names): the form privateAddress reads.
const names = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/link.json", import.meta.url))).names

test("every private address the link's vectors give is one, and the same with a letter or the name changed is none", () => {
  assert.ok(names.length > 0)
  for (const {name, address} of names) {
    assert.equal(privateAddress(address), true, address)
    assert.equal(homeMessage({home: address, account: ACCOUNT, proxy: PROXY}), true, address)
    for (const other of [address.replace(name, name.toUpperCase()), address.replace(name, name.slice(0, -1)), address.replace(name, name + "a"),
      address.replace(name, name.slice(0, -1) + "1"), address.replace(".localhost", ".example.com"), address.replace("http://", "https://"),
      address + "/", address.replace(name, "x" + name.slice(1))]) {
      assert.equal(privateAddress(other), false, other)
    }
  }
})

test("a route comes with a CYFR's private address alone", () => {
  for (const h of ["https://cyfr.example.com", "http://localhost:4000", "http://h-xeypbemm44chehc5.example.com:4000", "http://h-XEYPBEMM44CHEHC5.localhost:4000"]) {
    assert.equal(homeMessage({home: h, account: ACCOUNT, proxy: PROXY}), false, h)
    assert.equal(run([ready, home({home: h})]).s.name, "ended", h)
  }
  assert.equal(homeMessage({home: LINKED, account: ACCOUNT, proxy: PROXY}), true)
  assert.equal(homeMessage({home: "http://h-xeypbemm44chehc5.localhost", account: ACCOUNT, proxy: PROXY}), true, "port 80")
})

test("an invitation's code opens the CYFR's invitation page on the passkey road, and is held for its attempt alone", () => {
  const passkey = run([ready, home({invite: CODE}), opened()], true)
  assert.deepEqual(passkey.effects.find((e) => e.root), {root: {home: LINKED, path: "/", invite: CODE}})
  assert.ok(!JSON.stringify(passkey.s).includes(CODE), "opened: no code held")
  for (const [end, events] of Object.entries({
    "a lock while proposed": [ready, home({invite: CODE}), locked()],
    "cyfr gone": [ready, home({invite: CODE}), {type: "gone", why: "it ended"}],
    "a newer proposal": [ready, home({invite: CODE}), home({}, 2)]
  })) {
    assert.ok(!JSON.stringify(run(events, true).s).includes(CODE), end)
  }
  for (const [where, screen] of [["off the passkey road", ""], ["on the box's screen", "/home/alice/cyfr"]]) {
    for (const events of [[ready, home({invite: CODE})], [ready, home({invite: CODE}), opened()]]) {
      assert.ok(!JSON.stringify(run(events, false, screen)).includes(CODE), `${where} the code is dropped as it arrives (${events.length} events)`)
    }
  }
  const setup = run([ready, home({setup: "ab".repeat(32)}), opened()], true)
  assert.deepEqual(setup.effects.find((e) => e.root), {root: {home: LINKED, path: "/", setup: "ab".repeat(32)}}, "a setup link's token as a folder's")
})
