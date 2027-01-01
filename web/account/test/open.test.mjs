// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {kindOf} from "../src/open_link.js"
import {isPhone, shows} from "../src/pages/open.js"

const vectors = JSON.parse(readFileSync(new URL("../../../contracts/vectors/link.json", import.meta.url), "utf8"))
const html = readFileSync(new URL("../src/open.html", import.meta.url), "utf8")
/** What stands behind the `#` of a page's address. */
const behind = (page) => page.split("#").slice(1).join("#")
const [REACHES, INVITES] = vectors.pages
/** A first administrator's link as a page would have it, which none is given. */
const SETUP = behind(vectors.page_refusals.find(({why}) => why.startsWith("a setup link")).text)

/** The page of `directory` in memory, opened at /open#`text`: what it shows, where it went and what it copied. */
function opened(text, {directory = "https://cyfr.run", isPhone = false, copy = async () => {}} = {}) {
  const made = (id, hidden) => ({id, hidden, textContent: ""})
  const elements = new Map([...html.matchAll(/<(\w+)[^>]*\bid="([^"]+)"[^>]*>/g)].map(([tag, name, id]) => [id, {...made(id, /\shidden[\s>]/.test(tag)), name}]))
  const sections = [...elements.values()].filter(({name}) => name === "section")
  for (const section of sections) {
    const [, id, text] = html.split(`<section id="${section.id}"`)[1].match(/^[\s\S]*?(?:<h1(?: id="([^"]+)")?>([^<]*)<\/h1>|<\/section>)/)
    const heading = Object.assign(elements.get(id) ?? made(undefined, false), {textContent: text, focus: () => (doc.activeElement = heading)})
    section.querySelector = () => heading
  }
  const doc = {activeElement: null, title: html.match(/<title>([^<]*)</)[1], getElementById: (id) => elements.get(id), querySelectorAll: () => sections}
  const [went, copied] = [[], []]
  const env = {
    isPhone,
    location: {origin: directory, hash: `#${text}`},
    navigate: (url) => went.push(url),
    copy: async (given) => (await copy(given), copied.push(given))
  }
  shows(doc, env)
  return {doc, env, went, copied, at: (id) => elements.get(id), section: () => sections.filter(({hidden}) => !hidden).map(({id}) => id)}
}

test("each page of the vectors says what its link is, and hands on that link and its own address, each by a press alone", async () => {
  for (const {page: address, text, directory, why} of vectors.pages) {
    const page = opened(behind(address), {directory})
    const title = text.includes("/invite#") ? "You've been invited to a CYFR" : "Open this CYFR in the app"
    assert.deepEqual([page.section(), page.at("link-title").textContent, page.went, page.copied], [["link"], title, [], []], why)
    assert.equal(page.at("opens").textContent, "If you have the app, let your browser open it. On Linux it may ask about “xdg-open” instead of CYFR.")
    page.at("go").onclick()
    await page.at("copy").onclick()
    assert.deepEqual([page.went, page.copied, page.at("copied").textContent], [[text], [address], "Copied."], why)
  }
})

test("what the vectors refuse behind a page's # is taken by none, and a first administrator's is told in every spelling", () => {
  const own = vectors.page_refusals.filter(({text}) => text.startsWith("https://cyfr.run/open#"))
  assert.ok(own.length > 10)
  for (const {text, newer, why} of own) assert.equal(kindOf(behind(text)), newer ? "newer" : why.startsWith("a setup link") ? "setup" : "broken", why)
  // A link refused for its port, its address or its key is refused here too. An address is read by the app: here it has the form of one.
  for (const {text, newer, by_address: byAddress, why} of vectors.link_refusals.filter(({text}) => text.startsWith("cyfr://link/"))) {
    const want = newer ? "newer" : byAddress ? "reaches" : text.includes("/setup") ? "setup" : "broken"
    assert.equal(kindOf(text.slice("cyfr://link/".length).replace("#", "/")), want, why)
  }
  const first = vectors.links.find(({role}) => role === "setup").text
  for (const text of [first, first.slice("cyfr://link/".length), SETUP.slice(0, -1), "1/setup", "2/4000/setup/x"]) assert.equal(kindOf(text), "setup", text)
})

test("on a phone the page says first that the link is for a computer, and has the copy alone", async () => {
  const ON_COMPUTER = {phone: true, go: false, computer: false, get: false}
  for (const phone of [false, true]) {
    const page = opened(behind(INVITES.page), {isPhone: phone})
    for (const [id, hidden] of Object.entries(ON_COMPUTER)) assert.equal(page.at(id).hidden, hidden !== phone, id)
    assert.equal(page.at("copy").hidden, false)
    await page.at("copy").onclick()
    assert.deepEqual(page.copied, [INVITES.page])
  }
  assert.ok(html.indexOf('id="phone"') < html.indexOf("This link opens in the CYFR app"))
  const is = (userAgent, maxTouchPoints = 0) => isPhone({userAgent, maxTouchPoints})
  const mac = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
  assert.deepEqual([is("Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36", 5), is("Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X)", 5), is(mac, 5)], [true, true, true])
  assert.deepEqual([is(mac), is("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36"), is("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", 10)], [false, false, false])
})

test("a first administrator's link, a newer one and a broken one go nowhere", () => {
  for (const [text, section] of [[SETUP, "setup"], [`2${behind(REACHES.page).slice(1)}`, "newer"], [behind(INVITES.page).slice(0, -1), "broken"], ["", "broken"]]) {
    const page = opened(text)
    assert.deepEqual(page.section(), [section])
    assert.deepEqual([page.at("go").onclick, page.at("copy").onclick], [undefined, undefined])
  }
})

test("the page writes the link nowhere, whatever it is and whatever is pressed", async () => {
  for (const text of [...vectors.pages.map(({page}) => page), ...vectors.page_refusals.map(({text}) => text)].filter((text) => text.includes("#"))) {
    const page = opened(behind(text), {copy: () => Promise.reject(new Error("denied"))})
    page.at("go").onclick?.()
    await page.at("copy").onclick?.()
    const written = [...html.matchAll(/\bid="([^"]+)"/g)].map(([, id]) => JSON.stringify(page.at(id))).join("")
    for (const part of behind(text).split("/").filter((part) => part.length > 20)) assert.ok(!written.includes(part), part)
  }
})

test("a clipboard that takes nothing is said, with another way", async () => {
  const page = opened(behind(INVITES.page), {copy: () => Promise.reject(new Error("denied"))})
  await page.at("copy").onclick()
  assert.deepEqual([page.at("copied").hidden, page.at("copy-error").textContent], [true, "The link could not be copied. Copy this page's whole address instead."])
})

test("another link in the same tab takes the place of the first, and what was said of that is gone", async () => {
  const page = opened(behind(INVITES.page))
  await page.at("copy").onclick()
  page.env.location.hash = `#${behind(REACHES.page)}`
  shows(page.doc, page.env)
  assert.deepEqual([page.at("copied").hidden, page.at("copied").textContent], [true, ""])
  page.at("go").onclick()
  assert.deepEqual([page.at("link-title").textContent, page.went], ["Open this CYFR in the app", [REACHES.text]])
  page.env.location.hash = `#${SETUP}`
  shows(page.doc, page.env)
  assert.deepEqual(page.section(), ["setup"])
  const title = "This link opens in the CYFR app alone"
  assert.deepEqual([page.doc.title, page.doc.activeElement?.textContent], [title, title], "and who does not see it hears so")
})

test("a copy that ends once another link is shown says nothing of that one, which is on no clipboard then", async () => {
  for (const ends of ["resolve", "reject"]) {
    const writes = []
    const page = opened(behind(INVITES.page), {copy: () => new Promise((resolve, reject) => writes.push({resolve, reject}))})
    const first = page.at("copy").onclick()
    page.env.location.hash = `#${behind(REACHES.page)}`
    shows(page.doc, page.env)
    const second = page.at("copy").onclick()
    writes[1].resolve()
    await second
    assert.equal(page.at("copied").textContent, "Copied.")
    writes[0][ends]()
    await first
    assert.deepEqual([page.at("copied").textContent, page.at("copy-error").textContent, page.copied.at(-1)], ends === "resolve" ? ["", "", INVITES.page] : ["Copied.", "", REACHES.page], ends)
  }
})

test("the page loads its own script and the pages' stylesheet, and its script asks nothing of a network or a storage", () => {
  assert.deepEqual([...html.matchAll(/(?:src|href)="([^"]+)"/g)].map(([, to]) => to), ["/account/account.css", "/account/open.js", "https://github.com/cyfrworks/cyfr/releases", "/legal/terms", "/legal/privacy"])
  const script = readFileSync(new URL("../dist/open.js", import.meta.url), "utf8")
  assert.doesNotMatch(script, /fetch|XMLHttpRequest|WebSocket|EventSource|sendBeacon|serviceWorker|import\(|Storage|cookie|innerHTML|https?:/)
})

test("the page of another build than its script's says that it was changed, and hands nothing on", async () => {
  const made = (tag) => ({tag, addEventListener() {}})
  const main = {replaceChildren: (...children) => (main.children = children)}
  globalThis.document = {createElement: made, getElementById: () => assert.fail("the page is run"), querySelector: (what) => (what === "main" ? main : {content: "0123456789abcdef"})}
  globalThis.window = {location: {hash: `#${behind(INVITES.page)}`}, addEventListener: () => assert.fail("it hears of another link")}
  try {
    await import("../src/open.js?another")
    assert.deepEqual(main.children.map(({textContent}) => textContent), ["This page was changed meanwhile", "Load it again"])
  } finally {
    delete globalThis.document
    delete globalThis.window
  }
})
