// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The terms on the app's own pages: the page carries their markdown as
// text, and its script (internal/shell/markdown.js, then terms.js) draws
// it as the account pages do, never as its marks.

import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8")
const reading = read("../../internal/shell/markdown.js")
const draw = read("../../internal/shell/terms.js")

// As much of a page as the script asks for: elements that hold elements
// and text, and write themselves out.
class Element {
  constructor(tag, attributes = {}, children = []) {
    Object.assign(this, {tag, attributes, childNodes: children})
  }
  append(...children) {
    this.childNodes.push(...children)
    for (const child of children) if (child instanceof Element) child.parent = this
  }
  replaceChildren(...children) {
    this.childNodes = []
    this.append(...children)
  }
  replaceWith(...nodes) {
    this.parent.childNodes.splice(this.parent.childNodes.indexOf(this), 1, ...nodes)
  }
  setAttribute(name, value) {
    this.attributes[name] = value
  }
  getAttribute(name) {
    return this.attributes[name] ?? null
  }
  hasAttribute(name) {
    return name in this.attributes
  }
  querySelectorAll(tag) {
    const found = this.childNodes.flatMap((c) => (c instanceof Element ? [c, ...c.querySelectorAll("*")] : []))
    return tag === "*" ? found : found.filter((c) => c.tag === tag)
  }
  get textContent() {
    return this.childNodes.map((c) => c.textContent ?? c).join("")
  }
  get html() {
    return this.childNodes.map((c) => (c instanceof Element ? `<${c.tag}>${c.html}</${c.tag}>` : c)).join("")
  }
}

function drawn(markdown, attributes) {
  const terms = new Element("div", attributes, [markdown])
  const page = {
    querySelectorAll: (selector) => (selector === ".terms" ? [terms] : []),
    createElement: (tag) => new Element(tag),
    createTextNode: (text) => text
  }
  new Function("document", (reading + draw).replace("export function", "function"))(page)
  return terms
}

const TERMS = "# Terms\n\n> **Placeholder.** A draft.\n\nSee [the policy](https://cyfr.run/policy)."

test("the app's copy of the terms' reading is the account pages'", () => {
  assert.equal(reading, read("../../../cyfr/assets/account/markdown.js"))
})

test("the app's page draws the terms, their links with them", () => {
  const terms = drawn(TERMS, {"data-links": ""})
  assert.equal(
    terms.html,
    "<h2>Terms</h2><blockquote><p><strong>Placeholder.</strong> A draft.</p></blockquote><p>See <a>the policy</a>.</p>"
  )
  assert.equal(terms.querySelectorAll("a")[0].getAttribute("href"), "https://cyfr.run/policy")
})

test("a machine's own screen draws a link as its words and its address", () => {
  assert.match(drawn(TERMS, {}).html, /<p>See the policy \(https:\/\/cyfr\.run\/policy\)\.<\/p>$/)
})
