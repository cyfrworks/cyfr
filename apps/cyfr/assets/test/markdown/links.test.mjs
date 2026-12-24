// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {describe, test} from "node:test"

import {linkKind, parseMarkdown, parseShared, resolveLinks} from "../../js/hooks/markdown_content.js"

// The account service's address, as a legal page's element names it.
const BASE = "https://cyfr.run"

// A rendered root holding anchors with these hrefs: the two calls
// resolveLinks makes on an element and its anchors, nothing else. The
// sanitized render that hands it real anchors is tests/markdown-proof's.
function rootOf(hrefs) {
  const anchors = hrefs.map((href) => {
    const attrs = {href}
    return {attrs, getAttribute: (name) => attrs[name], setAttribute: (name, value) => (attrs[name] = value)}
  })
  return {anchors, querySelectorAll: (selector) => (selector === "a[href]" ? anchors : [])}
}

describe("a legal page's links", () => {
  // Each form a page may name a path in becomes an anchor whose href is
  // the path, which resolveLinks then reads.
  const forms = [
    ["an inline link", "Report [it](/legal/ncii/report)."],
    ["a reference link with its definition", "Report [it][r].\n\n[r]: /legal/ncii/report"],
    ["the angle-bracket form", "Report [it](</legal/ncii/report>)."]
  ]
  for (const [name, raw] of forms) {
    test(`${name} renders as an anchor on the path`, () =>
      assert.equal(
        parseMarkdown(raw),
        '<p>Report <a href="/legal/ncii/report" target="_blank" rel="noopener noreferrer">it</a>.</p>\n'
      ))
  }

  test("a single-quoted HTML href passes to the sanitizer as written", () =>
    assert.equal(
      parseMarkdown("Report <a href='/legal/ncii/report'>it</a>."),
      "<p>Report <a href='/legal/ncii/report'>it</a>.</p>\n"
    ))

  test("code that shows a link stays text: no anchor, the source as written", () =>
    assert.equal(
      parseMarkdown("An example: `[it](/legal/ncii/report)`"),
      "<p>An example: <code>[it](/legal/ncii/report)</code></p>\n"
    ))

  test("a path, a relative path and a query resolve against the base", () => {
    const root = rootOf(["/legal/ncii/report", "legal/dmca", "?page=2"])
    resolveLinks(root, BASE)
    assert.deepEqual(
      root.anchors.map((a) => a.attrs.href),
      [`${BASE}/legal/ncii/report`, `${BASE}/legal/dmca`, `${BASE}/?page=2`]
    )
  })

  test("a link with an address of its own is left as it is", () => {
    const hrefs = ["https://example.com/x", "mailto:a@b.c", "#top", "//example.com/x"]
    const root = rootOf(hrefs)
    resolveLinks(root, BASE)
    assert.deepEqual(root.anchors.map((a) => a.attrs.href), hrefs)
  })
})

// A line of a chat that a person's Aqua wrote, read by whoever is in it.
describe("a chat line's links", () => {
  const own = ["https://cyfr.example", "http://localhost:4000"]
  const share = "shr_01936f43-8c2a-7b3e-9d4f-0a1b2c3d4e5f"
  const visit = `/visit/${share}`
  const cases = [
    ["a visit of this CYFR is its path", `https://cyfr.example${visit}`, visit],
    ["a visit at its other address too", `http://localhost:4000${visit}`, visit],
    ["a visit with more after it is none", `https://cyfr.example${visit}?next=/vault`, null],
    ["another address of this CYFR is none", "https://cyfr.example/vault", null],
    ["an address that reads as this CYFR's is none", "HTTPS://CYFR.example:443/x/../vault", null],
    ["a path of this page is none", "/vault", null],
    ["a script is none", "javascript:alert(1)", null],
    ["an address with a sign-in in it is none", "https://cyfr.example@evil.example/", null],
    ["no address is none", null, null],
    ["a web address is the web's", "https://example.com/a", "web"],
    ["a visit of what is no share's id is none", "https://cyfr.example/visit/shr_plans", null],
    ["a visit spelled another way is none", `https://cyfr.example/%76isit/${share}`, null],
    ["a visit with an empty fragment after it is none", `https://cyfr.example${visit}#`, null],
    ["this CYFR's host with a dot at its end is this CYFR's", "https://cyfr.example./vault", null],
    ["this CYFR's host at another port is this CYFR's", "https://cyfr.example:8443/vault", null],
    ["a host that holds this CYFR's name is the web's", `https://cyfr.example.evil${visit}`, "web"],
    // What Prima.Links.kind/2 calls no address of the web, here too.
    ["a backslash is none", "https://cyfr.example\\@evil.example/", null],
    ["a host of a dot alone is none", "https://./notes", null],
    ["a space is none", "https://example.com/a b", null],
    ["a control character is none", "https://example.com/a\u0001b", null],
    ["a host spelled in escapes is none", "https://cyfr%2Eexample/vault", null],
    ["a host in other letters is none", "https://ｃｙｆｒ.example/", null],
    ["a number a browser reads as another is none", "https://127.1/", null],
    ["a port there is none of is none", "https://example.com:99999/", null]
  ]
  for (const [name, href, kind] of cases) test(name, () => assert.equal(linkKind(href, own), kind))

  const web = (href, text) =>
    `<a href="${href}" title="${href}" target="_blank" rel="noopener noreferrer" data-link="web">${text}</a>`
  const drawn = [
    ["its formatting stands", "First **day**\n\n- one", "<p>First <strong>day</strong></p>\n<ul>\n<li>one</li>\n</ul>\n"],
    [
      "raw HTML is its words",
      'First **day** <span class="hidden">second day</span> third day.',
      "<p>First <strong>day</strong> &lt;span class=&quot;hidden&quot;&gt;second day&lt;/span&gt; third day.</p>\n"
    ],
    ["a block of raw HTML is its words", '<div class="hidden">\nsaid\n</div>', "<p>&lt;div class=&quot;hidden&quot;&gt;<br>said</p>\n<p>&lt;/div&gt;</p>\n"],
    ["a picture is its description", "![paper](http://markdown.test/paper.png)", "<p>paper</p>\n"],
    ["a picture named below is too", "![paper][p]\n\n[p]: http://markdown.test/paper.png", "<p>paper</p>\n"],
    [
      "a visit moves the page",
      `[plans](https://cyfr.example${visit})`,
      `<p><a href="${visit}" data-phx-link="redirect" data-phx-link-state="push" data-link="visit">plans</a></p>\n`
    ],
    ["a web address opens apart, and says where it goes", '[bank](https://example.com/a "bank.example")', `<p>${web("https://example.com/a", "bank")}</p>\n`],
    ["an address that would end its quotes does not", '[a](https://example.com/"onclick="b)', `<p>${web("https://example.com/&quot;onclick=&quot;b", "a")}</p>\n`],
    ["an address on its own leads to itself", "https://example.com/a?b=1", `<p>${web("https://example.com/a?b=1", "https://example.com/a?b=1")}</p>\n`],
    ["words that are the address, spelled another way, lead to it", "[HTTPS://Example.com:443](https://example.com/)", `<p>${web("https://example.com/", "HTTPS://Example.com:443")}</p>\n`],
    ["words that are another address lead nowhere", "[https://example.org/old](https://example.org/new)", "<p>https://example.org/old</p>\n"],
    ["words that hold another address lead nowhere", "[see **HTTP**://example.org/old](https://example.org/new)", "<p>see <strong>HTTP</strong>://example.org/old</p>\n"],
    ["words formatted within words are read as drawn", "[**http*s*://example.org/old**](https://example.org/new)", "<p><strong>http<em>s</em>://example.org/old</strong></p>\n"],
    ["a picture's description is a link's words too", "[![https://example.org/old](x.png)](https://example.org/new)", "<p>https://example.org/old</p>\n"],
    ["a visit's words are held to it too", `[https://example.org/](https://cyfr.example${visit}) https://cyfr.example${visit}`, `<p>https://example.org/ <a href="${visit}" data-phx-link="redirect" data-phx-link-state="push" data-link="visit">https://cyfr.example${visit}</a></p>\n`],
    ["any other link is its words", "[vault](https://cyfr.example/vault) [here](/vault)", "<p>vault here</p>\n"],
    ["a fence's language is no class of the page's", "```js hidden\"><img src=x>\n1\n```", '<pre><code class="hljs">1</code></pre>']
  ]
  for (const [name, raw, html] of drawn) test(name, () => assert.equal(parseShared(raw, own), html))
})
