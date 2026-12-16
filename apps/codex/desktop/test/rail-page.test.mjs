// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"
import vm from "node:vm"

// The rail's own script (internal/desktop/assets/rail.js), run against
// stand-ins for its page: the elements it reads by id, and its list's
// reads, each answer in turn, then the cyfr that served it gone (503).
const asset = (name) => readFileSync(new URL(`../../internal/desktop/assets/${name}`, import.meta.url), "utf8")
const script = asset("rail.js")
const page = asset("rail.html")

// An element, found within another by its class alone, as the script does.
function element(tag) {
  const listeners = {}
  const e = {tag, hidden: false, textContent: "", className: "", title: "", value: "", style: {setProperty() {}}, dataset: {}, attributes: {}, children: [], parentElement: null,
    setAttribute(k, v) { e.attributes[k] = v },
    append(...c) { for (const one of c) { one.parentElement = e; e.children.push(one) } },
    replaceChildren(...c) { e.children = []; e.append(...c) },
    replaceWith(other) {
      const {children} = e.parentElement
      children[children.indexOf(e)] = other
      other.parentElement = e.parentElement
    },
    querySelectorAll: (selector) => e.children.flatMap((c) => [...(`.${c.className.split(" ")[0]}` === selector ? [c] : []), ...c.querySelectorAll(selector)]),
    querySelector: (selector) => e.querySelectorAll(selector)[0] ?? null,
    addEventListener(type, f) { (listeners[type] ??= []).push(f) },
    fire(type, over = {}) {
      const event = {prevented: false, preventDefault() { this.prevented = true }, stopPropagation() { this.stopped = true }, ...over}
      for (const f of listeners[type] ?? []) f(event)
      return event
    },
    focus() { e.focused = true }, select() { e.selected = true }}
  return e
}

// The rail shown with each of `answers` in turn. `answer` gives it another
// once it has drawn those, `rename` is main's change of its address, and
// `went` is where its presses navigate.
async function rail(answers) {
  const ids = {cyfrs: element("ul"), said: element("p")}
  for (const id of ["setup", "update", "account"]) {
    ids[id] = element("a")
    element("li").append(ids[id])
  }
  const label = element("span")
  label.className = "name"
  ids.account.append(label)
  const went = []
  const onWindow = {}
  const location = {hash: "#read=r", assign: (to) => went.push(to)}
  let more = null
  const left = [...answers]
  const fetch = async () => {
    if (!left.length) await new Promise((resolve) => { more = resolve })
    const answer = left.shift()
    return answer ? {status: 200, ok: true, text: async () => JSON.stringify(answer)} : {status: 503, ok: false}
  }
  vm.runInNewContext(script, {
    location, history: {replaceState() { location.hash = "" }}, addEventListener: (type, f) => { onWindow[type] = f },
    sessionStorage: {setItem() {}, getItem: () => "r"}, URL, URLSearchParams, JSON, String, Promise, setTimeout, clearTimeout, fetch,
    document: {getElementById: (id) => ids[id], createElement: element}
  })
  const settled = () => new Promise((resolve) => setImmediate(resolve))
  await settled()
  const labelOf = (a) => a.children[1]
  return {ids, went,
    // Each row as it reads: its tile, the name under it (without the breaks
    // it may take), its title and what it says to a screen reader.
    rows: () => ids.cyfrs.children.map((li) => li.children[0]).map((a) => ({tile: a.children[0].textContent,
      name: labelOf(a).textContent.replaceAll("​", ""), title: a.title, label: a.attributes["aria-label"]})),
    row: (address) => ids.cyfrs.querySelectorAll(".cyfr").find((a) => a.dataset.cyfr === address),
    async answer(one) {
      left.push(one)
      more()
      await settled()
    },
    rename(address) {
      location.hash = "#rename=" + encodeURIComponent(address)
      onWindow.hashchange()
    }}
}

const BOX = {cyfr: "http://127.0.0.1:7340", box: true, name: "cyfr"}
const ANA = {cyfr: "https://cyfr.example.com", name: "Ana's CYFR"}
const WORK = {cyfr: "https://work.example.org", name: "Work"}

// On a box's screen the rail offers no Set up, and Update only while the
// box is unlocked: nothing of Update CYFR shows on a locked box. On a
// desktop both show.
test("the rail's foot offers Update on a box only while it is unlocked, and Set up never", async () => {
  const foot = async (answers) => {
    const {ids} = await rail(answers)
    return {setup: ids.setup.parentElement.hidden, update: ids.update.parentElement.hidden}
  }
  assert.deepEqual(await foot([{cyfrs: [BOX], locked: true, seq: 1}]), {setup: true, update: true}, "a locked box")
  assert.deepEqual(await foot([{cyfrs: [BOX], locked: true, seq: 1}, {cyfrs: [BOX], seq: 2}]), {setup: true, update: false},
    "the box unlocked")
  assert.deepEqual(await foot([{cyfrs: [BOX], seq: 1}, {cyfrs: [BOX], locked: true, seq: 2}]), {setup: true, update: true},
    "the box locked again")
  assert.deepEqual(await foot([{cyfrs: [], seq: 1}]), {setup: false, update: false}, "a desktop")
})

// The account signed in, at the rail's foot, is the one thing that says whose
// CYFRs these are: the page has no heading of its own.
test("the account signed in shows at the rail's foot, last, and none where cyfr names none, as on a box", async () => {
  const signed = await rail([{cyfrs: [ANA], account: "@ana", seq: 1}])
  const {account} = signed.ids
  assert.deepEqual([account.parentElement.hidden, account.children[0].textContent, account.title, account.attributes["aria-label"]],
    [false, "@ana", "Signed in as @ana", "Signed in as @ana, menu"])
  await signed.answer({cyfrs: [ANA], account: "@ana-maria", seq: 2})
  assert.equal(account.children[0].textContent, "@ana-maria")
  for (const cyfrs of [[ANA], [BOX]]) assert.equal((await rail([{cyfrs, seq: 1}])).ids.account.parentElement.hidden, true)
  assert.match(page, /<li hidden><a class="account" id="account" href="\/rail\/account">/, "and none before the first read")
  assert.ok(page.indexOf('id="account"') > Math.max(...["cyfrs", "connect", "setup", "update"].map((id) => page.indexOf(`id="${id}"`))), "last")
  assert.doesNotMatch(page, /<h\d|class="mark"/, "no heading")
})

// What each CYFR is called is cyfr's to say (internal/desktop rail.go
// railNow), so the page shows the name it answers; every row's title stays
// its address, which a screen reader hears beside the name.
test("each CYFR reads the name cyfr answers for it, with its address beside it", async () => {
  const local = "http://h-xeypbemm44chehc5.localhost:4000"
  const {rows} = await rail([{seq: 1, cyfrs: [
    {cyfr: local, name: "cyfr"},
    {cyfr: "https://cyfr.example.com", name: "cyfr.example.com"},
    {cyfr: "https://home.example.com", name: "moonmoon · home"},
    {cyfr: "https://ada.example.net", name: "ada-lovelace"}
  ]}])
  assert.deepEqual(rows(), [
    {tile: "C", name: "cyfr", title: local, label: "cyfr, " + local},
    {tile: "CE", name: "cyfr.example.com", title: "https://cyfr.example.com", label: "cyfr.example.com, https://cyfr.example.com"},
    {tile: "MH", name: "moonmoon · home", title: "https://home.example.com", label: "moonmoon · home, https://home.example.com"},
    {tile: "AL", name: "ada-lovelace", title: "https://ada.example.net", label: "ada-lovelace, https://ada.example.net"}
  ])
})

// A tile's letters are whole characters: a name that begins outside the
// basic plane shows that letter, never half of its pair.
test("a tile's letters are whole characters, also outside the basic plane", async () => {
  const {rows} = await rail([{seq: 1, cyfrs: [
    {cyfr: "http://h-aaaaaaaaaaaaaaaa.localhost:4000", name: "\u{20BB7}野"},
    {cyfr: "http://h-bbbbbbbbbbbbbbbb.localhost:4000", name: "\u{1D400}da-\u{1D401}ob"}
  ]}])
  assert.deepEqual(rows().map((r) => r.tile), ["\u{20BB7}", "\u{1D400}\u{1D401}"])
})

test("a row's menu is asked of main under that CYFR's address and the name its row shows", async () => {
  const {row, went} = await rail([{cyfrs: [ANA, WORK], seq: 1}])
  row(WORK.cyfr).fire("contextmenu")
  assert.deepEqual(went, ["/rail/menu?cyfr=" + encodeURIComponent(WORK.cyfr) + "&name=" + encodeURIComponent(WORK.name)])
})

// The field a row takes a name in, where main asked for one (#rename).
async function renaming(address = ANA.cyfr) {
  const shown = await rail([{cyfrs: [ANA, WORK], seq: 1}])
  shown.rename(address)
  const field = shown.row(address)?.children[1]
  return {...shown, field}
}

test("a row main asks to rename takes the name in its own place: Return gives it to main, under that CYFR's address", async () => {
  const {field, went, rows, row} = await renaming()
  assert.deepEqual([field.tag, field.value, field.maxLength, field.attributes["aria-label"]], ["input", ANA.name, 40, "Name for " + ANA.cyfr])
  assert.ok(field.focused && field.selected, "ready to type over")
  assert.equal(row(WORK.cyfr).children[1].tag, "span", "no other row does")
  field.value = "  Ana & Bo's office  "
  assert.ok(field.fire("keydown", {key: "o"}).stopped, "a key typed is the field's, not the row's")
  assert.deepEqual(went, [])
  field.fire("keydown", {key: "Enter"})
  assert.deepEqual(went, ["/rail/name?cyfr=" + encodeURIComponent(ANA.cyfr) + "&name=" + encodeURIComponent("Ana & Bo's office")])
  field.fire("keydown", {key: "Enter"})
  field.fire("blur")
  assert.equal(went.length, 1, "once")
  assert.equal(rows()[0].name, ANA.name, "the row is drawn again, as cyfr last answered it")
})

test("a name left by Escape, by leaving the field, empty or unchanged goes nowhere, and the row is drawn again", async () => {
  for (const [why, value, end] of [["Escape", "Other", (f) => f.fire("keydown", {key: "Escape"})], ["left", "Other", (f) => f.fire("blur")],
    ["empty", "   ", (f) => f.fire("keydown", {key: "Enter"})], ["unchanged", ANA.name, (f) => f.fire("keydown", {key: "Enter"})]]) {
    const {field, went, rows} = await renaming()
    field.value = value
    end(field)
    assert.deepEqual([went, rows()[0].name], [[], ANA.name], why)
  }
  const {row, went, rename} = await renaming("https://gone.example")
  assert.equal(row(ANA.cyfr).children[1].tag, "span", "a CYFR the list does not hold renames none")
  rename(WORK.cyfr)
  assert.equal(row(WORK.cyfr).children[1].tag, "input", "asked again, for one it holds")
  assert.deepEqual(went, [])
})

test("a list read while a row takes a name leaves the field as it is, and is drawn once the name ends", async () => {
  const {field, rows, row, answer, went} = await renaming()
  field.value = "Typing"
  await answer({cyfrs: [{...ANA, name: "Renamed elsewhere"}, WORK], seq: 2})
  assert.equal(row(ANA.cyfr).children[1], field, "the field stands")
  assert.equal(field.value, "Typing")
  field.fire("keydown", {key: "Escape"})
  assert.deepEqual([rows()[0].name, went], ["Renamed elsewhere", []])
})
