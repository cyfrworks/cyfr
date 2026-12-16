// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A CYFR cyfr reaches by its link (src/states.js, src/policy.js): the
// engine's route to its private address, given to the content's session
// as the CYFR is proposed and to every content session made while main
// keeps to it.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {homeMessage, linkRoute, privateAddress} from "../src/policy.js"
import {initial, routeOf, step} from "../src/states.js"

const READY = "http://127.0.0.1:7340/bootstrap/#token=dG9rZW4"
const RAIL = "http://127.0.0.1:7340/rail/#read=cmVhZA"
const RAIL_AT = "http://127.0.0.1:7340/rail/"
const UPDATE = "http://127.0.0.1:7340/update/#read=cmVhZA"
const ready = {type: "ready", url: READY, message: {type: "ready", url: READY, rail: RAIL, update: UPDATE}}
const LINKED = "http://h-xeypbemm44chehc5.localhost:4000"
const PROXY = "socks5://127.0.0.1:41234"
const BOX = "/home/ana/cyfr"
const home = (over = {}, attempt = 1) => ({type: "home", message: {type: "home", home: LINKED, attempt, proxy: PROXY, ...over}})
const opened = (attempt = 1) => {
  const url = LINKED + "/auth/device/complete#dGlja2V0"
  return {type: "opened", home: LINKED, url, message: {type: "opened", home: LINKED, attempt, url}}
}
const boxOpened = (attempt = 1) => ({type: "opened", home: LINKED, message: {type: "opened", home: LINKED, attempt}})
const locked = (h = "") => ({type: "locked", message: h ? {type: "locked", home: h} : {type: "locked"}})
const forgot = {type: "forgot"}
// The two places main runs, each with how cyfr says a CYFR opened there.
const PLACES = [["the app", "", opened], ["the box's screen", BOX, boxOpened]]

function run(events, screen = "") {
  let s = initial(screen)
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

test("the content's session takes a proposed CYFR's route before main answers, and its own setting back once main keeps to none with one", () => {
  for (const [where, screen, opens] of PLACES) {
    const proposed = run([ready, home()], screen)
    const kinds = proposed.effects.map((e) => Object.keys(e)[0])
    assert.deepEqual(proposed.effects.filter((e) => e.route), [{route: {proxy: PROXY}}], where)
    assert.ok(kinds.indexOf("route") < kinds.indexOf("send"), `${where}: routed before home-ready`)
    assert.equal(routeOf(proposed.s), PROXY, where)
    const open = run([ready, home(), opens()], screen)
    assert.deepEqual([routeOf(open.s), open.effects.filter((e) => e.route).length], [PROXY, 1], `${where}: open: given once`)
    const kept = run([ready, home(), opens(), locked(LINKED), forgot], screen)
    assert.deepEqual([kept.s.name, routeOf(kept.s), kept.effects.filter((e) => e.route).length], ["open", PROXY, 1], `${where}: a lock that keeps to it`)
    for (const [end, events] of Object.entries({
      "a lock that keeps to none": [ready, home(), opens(), locked(), forgot],
      "a lock while proposed": [ready, home(), locked(), forgot],
      "a newer proposal with none": [ready, home(), home({home: "https://cyfr.example.com", proxy: undefined}, 2)],
      "a departure": [ready, home(), opens(), {type: "navigate", window: "rail", url: RAIL_AT + "connect", target: "top", asker: "top", showing: RAIL_AT, by: RAIL_AT},
        {type: "parted", id: 1}, {type: "left", message: {type: "left", id: 1}}]
    })) {
      const {s, effects} = run(events, screen)
      assert.equal(routeOf(s), "", `${where}: ${end}`)
      assert.deepEqual(effects.filter((e) => e.route), [{route: {proxy: PROXY}}, {route: {proxy: ""}}], `${where}: ${end}: given back`)
    }
    const plain = run([ready, home({home: "https://cyfr.example.com", proxy: undefined})], screen)
    assert.equal(plain.effects.some((e) => e.route), false, `${where}: a CYFR elsewhere has no route`)
    assert.equal(routeOf(plain.s), "", where)
  }
})

test("a route that cannot be given closes the content, the chooser then saying why: by a departure in the app, by a lock on the box's screen; a stale one changes nothing", () => {
  const unrouted = {type: "unrouted"}
  for (const [where, screen, opens] of PLACES) {
    for (const events of [[ready, home()], [ready, home(), opens()]]) {
      const {s, effects} = run([...events, unrouted], screen)
      assert.equal(s.name, "locking", `${where}, ${events.length} events`)
      assert.ok(effects.some((e) => e.close) && effects.some((e) => e.send?.type === (screen ? "lock" : "leave")), where)
      assert.ok(!effects.some((e) => e.send?.type === (screen ? "leave" : "lock")), where)
      const end = screen ? [locked()] : [{type: "parted", id: 1}, {type: "left", message: {type: "left", id: 1}}]
      const told = run([...events, unrouted, ...end], screen)
      assert.equal(told.s.name, "chooser", where)
      assert.deepEqual(told.effects.at(-1), {chooser: [`unrouted ${LINKED}`]}, `${where}: connecting to none by itself`)
      assert.deepEqual(run([...events, unrouted, unrouted], screen).effects, effects, `${where}: once`)
    }
    const none = run([ready, home({home: "https://cyfr.example.com", proxy: undefined}), unrouted], screen)
    assert.equal(none.s.name, "proposed", `${where}: no route, nothing to refuse`)
  }
})

// The private addresses the link's one definition gives (internal/link
// name.go, tests/fixtures/link.json names): the form privateAddress reads.
const names = JSON.parse(readFileSync(new URL("../../../../tests/fixtures/link.json", import.meta.url))).names

test("every private address the link's vectors give is one, and the same with a letter or the name changed is none", () => {
  assert.ok(names.length > 0)
  for (const {name, address} of names) {
    assert.equal(privateAddress(address), true, address)
    assert.equal(homeMessage({home: address, proxy: PROXY}), true, address)
    for (const other of [address.replace(name, name.toUpperCase()), address.replace(name, name.slice(0, -1)), address.replace(name, name + "a"),
      address.replace(name, name.slice(0, -1) + "1"), address.replace(".localhost", ".example.com"), address.replace("http://", "https://"),
      address + "/", address.replace(name, "x" + name.slice(1))]) {
      assert.equal(privateAddress(other), false, other)
    }
  }
})

test("a route comes with a CYFR's private address alone", () => {
  for (const h of ["https://cyfr.example.com", "http://localhost:4000", "http://h-xeypbemm44chehc5.example.com:4000", "http://h-XEYPBEMM44CHEHC5.localhost:4000"]) {
    assert.equal(homeMessage({home: h, proxy: PROXY}), false, h)
    assert.equal(run([ready, home({home: h})]).s.name, "ended", h)
  }
  assert.equal(homeMessage({home: LINKED, proxy: PROXY}), true)
  assert.equal(homeMessage({home: "http://h-xeypbemm44chehc5.localhost", proxy: PROXY}), true, "port 80")
})
