// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

import {appLink, kindOf} from "../src/open_link.js"
import {shows} from "../src/pages/open.js"

const vectors = JSON.parse(readFileSync(new URL("../../../contracts/vectors/link.json", import.meta.url), "utf8"))
const html = readFileSync(new URL("../src/open.html", import.meta.url), "utf8")
const SCHEME = "cyfr://link/"
/** A link's text as it stands behind the `#` of /open. */
const behind = (text) => text.slice(SCHEME.length).replace("#", "/")
const KINDS = {"": "reaches", invite: "invitation", setup: "setup"}
const linkOf = (role) => behind(vectors.links.find((link) => link.role === role).text)

/** The page in memory, opened at /open#`text`: what it shows, where it went and what it copied. */
function opened(text, copy = async () => {}) {
  const made = (id, hidden) => ({id, hidden, textContent: ""})
  const elements = new Map([...html.matchAll(/<(\w+)[^>]*\bid="([^"]+)"[^>]*>/g)].map(([tag, name, id]) => [id, {...made(id, /\shidden[\s>]/.test(tag)), name}]))
  const sections = [...elements.values()].filter(({name}) => name === "section")
  const doc = {getElementById: (id) => elements.get(id), querySelectorAll: () => sections}
  const [went, copied] = [[], []]
  const env = {
    location: {origin: "https://dir.test", hash: `#${text}`},
    navigate: (url) => went.push(url),
    copy: async (given) => (await copy(given), copied.push(given))
  }
  shows(doc, env)
  return {doc, env, went, copied, at: (id) => elements.get(id), section: () => sections.filter(({hidden}) => !hidden).map(({id}) => id)}
}

test("each link of the vectors is told for what it is, and none that they refuse by its form is taken", () => {
  for (const {text, role, why} of vectors.links) assert.equal(kindOf(behind(text)), KINDS[role], why)
  for (const {text, newer, by_address: byAddress, why} of vectors.link_refusals) {
    if (!text.startsWith(SCHEME)) continue
    // An address is read by the app: here it has the form of one.
    const want = newer ? "newer" : byAddress ? "reaches" : text.includes("/setup") ? "setup" : "broken"
    assert.equal(kindOf(behind(text)), want, why)
  }
})

test("a link with its own # behind the page's, or written out behind it, is none, and a first administrator's is told in every spelling", () => {
  const invites = vectors.links.find(({role}) => role === "invite").text
  for (const text of ["", "/", "1", invites, invites.slice(SCHEME.length), `${linkOf("invite")}/`, `${linkOf("invite")}?x=1`, `${linkOf("invite")}.`]) assert.equal(kindOf(text), "broken", text)
  const first = vectors.links.find(({role}) => role === "setup").text
  for (const text of [first, first.slice(SCHEME.length), behind(first), behind(first).slice(0, -1), "1/setup", "2/4000/setup/x"]) assert.equal(kindOf(text), "setup", text)
})

test("an invitation and a plain link go to the app and to the clipboard, each by a press alone", async () => {
  for (const [role, title] of [["invite", "You've been invited to a CYFR"], ["", "Open this CYFR in the app"]]) {
    const text = linkOf(role)
    const page = opened(text)
    assert.deepEqual([page.section(), page.at("link-title").textContent, page.went, page.copied], [["link"], title, [], []])
    page.at("go").onclick()
    await page.at("copy").onclick()
    assert.deepEqual([page.went, page.copied], [[appLink(text)], [`https://dir.test/open#${text}`]])
    assert.equal(appLink(text), `run.cyfr.app:/open#${text}`)
    assert.equal(page.at("copied").textContent, "Copied.")
  }
})

test("a first administrator's link, a newer one and a broken one go nowhere", () => {
  for (const [text, section] of [[linkOf("setup"), "setup"], [`2${linkOf("").slice(1)}`, "newer"], [linkOf("invite").slice(0, -1), "broken"], ["", "broken"]]) {
    const page = opened(text)
    assert.deepEqual(page.section(), [section])
    assert.deepEqual([page.at("go").onclick, page.at("copy").onclick], [undefined, undefined])
  }
})

test("the page writes the link nowhere, whatever it is and whatever is pressed", async () => {
  for (const {text} of [...vectors.links, ...vectors.link_refusals]) {
    const page = opened(behind(text), () => Promise.reject(new Error("denied")))
    page.at("go").onclick?.()
    await page.at("copy").onclick?.()
    const written = [...html.matchAll(/\bid="([^"]+)"/g)].map(([, id]) => JSON.stringify(page.at(id))).join("")
    for (const part of behind(text).split("/").filter((part) => part.length > 20)) assert.ok(!written.includes(part), part)
  }
})

test("a clipboard that takes nothing is said, with another way", async () => {
  const page = opened(linkOf("invite"), () => Promise.reject(new Error("denied")))
  await page.at("copy").onclick()
  assert.deepEqual([page.at("copied").hidden, page.at("copy-error").textContent], [true, "The link could not be copied. Copy this page's whole address instead."])
})

test("another link in the same tab takes the place of the first", () => {
  const page = opened(linkOf("invite"))
  page.env.location.hash = `#${linkOf("")}`
  shows(page.doc, page.env)
  page.at("go").onclick()
  assert.deepEqual([page.at("link-title").textContent, page.went], ["Open this CYFR in the app", [appLink(linkOf(""))]])
  page.env.location.hash = `#${linkOf("setup")}`
  shows(page.doc, page.env)
  assert.deepEqual(page.section(), ["setup"])
})

test("the page loads its own script and the pages' stylesheet, and its script asks nothing of a network or a storage", () => {
  assert.deepEqual([...html.matchAll(/(?:src|href)="([^"]+)"/g)].map(([, to]) => to), ["/account/account.css", "/account/open.js", "https://github.com/cyfrworks/cyfr/releases", "/legal/terms", "/legal/privacy"])
  const script = readFileSync(new URL("../dist/open.js", import.meta.url), "utf8")
  assert.doesNotMatch(script, /fetch|XMLHttpRequest|WebSocket|EventSource|sendBeacon|serviceWorker|import\(|Storage|cookie|innerHTML|https?:/)
})
