// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"
import vm from "node:vm"

// The rail's own script (internal/desktop/assets/rail.js), run against
// stand-ins for its page: the elements it reads by id, and its list's
// reads, each answer in turn, then the cyfr that served it gone (503).
const script = readFileSync(new URL("../../internal/desktop/assets/rail.js", import.meta.url), "utf8")

function element() {
  return {hidden: false, textContent: "", className: "", style: {setProperty() {}}, attributes: {}, children: [],
    setAttribute(k, v) { this.attributes[k] = v }, append(...c) { this.children.push(...c) },
    addEventListener() {}, replaceChildren(...c) { this.children = c }, parentElement: {hidden: false}}
}

async function railShowing(answers) {
  const ids = {cyfrs: element(), said: element(), setup: element(), update: element()}
  const left = [...answers]
  const read = async () => {
    const answer = left.shift()
    return answer ? {status: 200, ok: true, text: async () => JSON.stringify(answer)} : {status: 503, ok: false}
  }
  let ended
  const done = new Promise((resolve) => { ended = resolve })
  const fetch = async (...args) => {
    const r = await read(...args)
    if (r.status === 503) ended()
    return r
  }
  vm.runInNewContext(script, {
    location: {hash: "#read=r", assign() {}}, history: {replaceState() {}},
    sessionStorage: {setItem() {}, getItem: () => "r"}, URL, URLSearchParams, JSON, String, Promise, setTimeout, clearTimeout, fetch,
    document: {getElementById: (id) => ids[id], createElement: () => element()}
  })
  await done
  // Each row as it reads: its tile, the name under it (without the breaks
  // it may take), its title and what it says to a screen reader.
  const rows = ids.cyfrs.children.map((li) => li.children[0]).map((a) => ({tile: a.children[0].textContent,
    name: a.children[1].textContent.replaceAll("\u200b", ""), title: a.title, label: a.attributes["aria-label"]}))
  return {setup: ids.setup.parentElement.hidden, update: ids.update.parentElement.hidden, rows}
}

const BOX = {cyfr: "http://127.0.0.1:7340", box: true, folder: "/home/ana/cyfr"}

// On a box's screen the rail offers no Set up, and Update only while the
// box is unlocked: nothing of Update CYFR shows on a locked box. On a
// desktop both show.
test("the rail's foot offers Update on a box only while it is unlocked, and Set up never", async () => {
  const foot = async (answers) => {
    const {setup, update} = await railShowing(answers)
    return {setup, update}
  }
  assert.deepEqual(await foot([{cyfrs: [BOX], locked: true, seq: 1}]), {setup: true, update: true}, "a locked box")
  assert.deepEqual(await foot([{cyfrs: [BOX], locked: true, seq: 1}, {cyfrs: [BOX], seq: 2}]), {setup: true, update: false},
    "the box unlocked")
  assert.deepEqual(await foot([{cyfrs: [BOX], seq: 1}, {cyfrs: [BOX], locked: true, seq: 2}]), {setup: true, update: true},
    "the box locked again")
  assert.deepEqual(await foot([{cyfrs: [], seq: 1}]), {setup: false, update: false}, "a desktop")
})

// A CYFR elsewhere reads the account the person confirmed with there, and
// "CYFR" before any; a CYFR on this computer keeps its folder's name,
// whatever account it holds. Two of the same name read their hosts beside
// it, so they are told apart by more than colour, and every row's title
// stays its address.
test("each CYFR reads its account's name, CYFR before one, its folder on this computer, and two alike read their hosts", async () => {
  const local = "http://h-xeypbemm44chehc5.localhost:4000"
  const {rows} = await railShowing([{seq: 1, cyfrs: [
    {cyfr: local, folder: "/home/ana/cyfr", name: "ana"},
    {cyfr: "https://cyfr.example.com"},
    {cyfr: "https://home.example.com", name: "moonmoon"},
    {cyfr: "https://work.example.org", name: "moonmoon"},
    {cyfr: "https://ada.example.net", name: "ada-lovelace"}
  ]}])
  assert.deepEqual(rows, [
    {tile: "C", name: "cyfr", title: local, label: "cyfr, " + local},
    {tile: "C", name: "CYFR", title: "https://cyfr.example.com", label: "CYFR, https://cyfr.example.com"},
    {tile: "M", name: "moonmoon · home", title: "https://home.example.com", label: "moonmoon · home, https://home.example.com"},
    {tile: "M", name: "moonmoon · work", title: "https://work.example.org", label: "moonmoon · work, https://work.example.org"},
    {tile: "AL", name: "ada-lovelace", title: "https://ada.example.net", label: "ada-lovelace, https://ada.example.net"}
  ])
})

// A tile's letters are whole characters: a folder whose name begins
// outside the basic plane shows that letter, never half of its pair.
test("a tile's letters are whole characters, also outside the basic plane", async () => {
  const {rows} = await railShowing([{seq: 1, cyfrs: [
    {cyfr: "http://h-aaaaaaaaaaaaaaaa.localhost:4000", folder: "/home/ana/\u{20BB7}\u91ce"},
    {cyfr: "http://h-bbbbbbbbbbbbbbbb.localhost:4000", folder: "/home/ana/\u{1D400}da-\u{1D401}ob"}
  ]}])
  assert.deepEqual(rows.map((r) => r.tile), ["\u{20BB7}", "\u{1D400}\u{1D401}"])
})
