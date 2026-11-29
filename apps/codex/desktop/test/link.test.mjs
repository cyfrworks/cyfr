// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A CYFR cyfr reaches by its link (src/states.js, src/policy.js): the
// engine's route to its private address, given to the content's session
// as the CYFR is proposed and to every content session made while main
// keeps to it, and its invitation's code, which opens its invitation page
// on the passkey road alone.

import assert from "node:assert/strict"
import {test} from "node:test"

import {homeMessage, linkRoute} from "../src/policy.js"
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

test("a CYFR proposed with a route gives the content's session the route before main answers, and every session made while main keeps to it", () => {
  for (const road of [false, true]) {
    const proposed = run([ready, home()], road)
    const kinds = proposed.effects.map((e) => Object.keys(e)[0])
    assert.deepEqual(proposed.effects.find((e) => e.route), {route: {proxy: PROXY}}, `road ${road}`)
    assert.ok(kinds.indexOf("route") < kinds.indexOf("send"), "routed before home-ready")
    assert.equal(routeOf(proposed.s), PROXY)
    const open = run([ready, home(), opened()], road)
    assert.equal(routeOf(open.s), PROXY, "open")
    const kept = run([ready, home(), opened(), locked(LINKED), forgot], road)
    assert.deepEqual([kept.s.name, routeOf(kept.s)], ["open", PROXY], "a lock that keeps to it")
    const none = run([ready, home(), opened(), locked(), forgot], road)
    assert.deepEqual([none.s.name, routeOf(none.s)], ["chooser", ""], "a lock that keeps to none")
  }
  const plain = run([ready, home({home: "https://cyfr.example.com", proxy: undefined})])
  assert.equal(plain.effects.some((e) => e.route), false, "a CYFR elsewhere has no route")
  assert.equal(routeOf(plain.s), "")
  assert.equal(routeOf(run([ready, home(), home({home: "https://cyfr.example.com", proxy: undefined}, 2)]).s), "",
    "a newer proposal with none ends it")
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
