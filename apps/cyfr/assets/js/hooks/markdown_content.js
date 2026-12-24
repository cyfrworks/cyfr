// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Markdown rendering hook — parses the element's data-raw-content with
// marked, highlights code blocks with highlight.js, and sanitizes the
// result with DOMPurify before it touches innerHTML. The allow/forbid
// lists below are the whole sanitizer policy for assistant- and
// user-authored markdown; loosen them only with the XSS surface in mind.
// An element that names data-link-base has its rendered links that name
// no address of their own resolved against that base (resolveLinks), and one
// that names data-own, this CYFR's origins, holds words another person's
// Aqua may have written: its links are told apart by them (tellLinks). A
// message keeps each of its line breaks; an element marked data-flow holds
// prose wrapped at its source, whose single line breaks are spaces, so its
// paragraphs flow to the width they are read at.

import {marked} from "../../vendor/marked.esm.js"
import DOMPurify from "../../vendor/purify.es.mjs"
import hljs from "../../vendor/highlight.min.js"

const HTML_ESCAPES = {"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"}

function escapeHTML(text) {
  return text.replace(/[&<>"']/g, (c) => HTML_ESCAPES[c])
}

// Configure marked's renderer once, through marked.use.
let markedConfigured = false
function ensureMarkedConfig() {
  if (markedConfigured) return
  markedConfigured = true
  marked.use({
    breaks: true,
    renderer: {
      // A fence that names no language is drawn plain: what it holds may be
      // prose, which a guessed language would colour as code.
      code({ text, lang }) {
        let highlighted
        if (!lang) {
          highlighted = escapeHTML(text)
        } else if (hljs.getLanguage(lang)) {
          highlighted = hljs.highlight(text, { language: lang }).value
        } else {
          highlighted = hljs.highlightAuto(text).value
        }
        return `<pre><code class="hljs${lang ? ` language-${lang}` : ""}">${highlighted}</code></pre>`
      },
      link({ href, title, tokens }) {
        const text = this.parser.parseInline(tokens)
        const titleAttr = title ? ` title="${title}"` : ""
        return `<a href="${href}"${titleAttr} target="_blank" rel="noopener noreferrer">${text}</a>`
      }
    }
  })
}

// The configured parse step: marked's HTML with highlighted code and links
// that open apart, before the sanitizer. Its output is never put in the
// page; cleanHTML sanitizes it first. `flow` reads a single line break as a
// space rather than a break.
export function parseMarkdown(raw, {flow = false} = {}) {
  ensureMarkedConfig()
  return marked.parse(raw, {breaks: !flow})
}

// The same step in two, for an answer being written: a message's blocks,
// and the HTML of some of them.
export function readBlocks(raw) {
  ensureMarkedConfig()
  return marked.lexer(raw)
}

export function blocksHTML(blocks) {
  return marked.parser(blocks)
}

export function cleanHTML(html) {
  return DOMPurify.sanitize(html, {
    ALLOWED_TAGS: [
      "h1","h2","h3","h4","h5","h6","p","br","hr","blockquote",
      "ul","ol","li","a","strong","em","del","code","pre",
      "table","thead","tbody","tr","th","td",
      "div","span","img","sup","sub","details","summary"
    ],
    ALLOWED_ATTR: ["href","src","alt","title","class","target","rel","open"],
    FORBID_TAGS: ["script","style","iframe","form","input","button","textarea"],
    FORBID_ATTR: ["onclick","onerror","onload","onmouseover"]
  })
}

// A link that names an address of its own: a scheme, a fragment of the
// page, or a host (//host/path).
const OWN_ADDRESS = /^\s*(?:[a-z][a-z0-9+.-]*:|#|\/\/)/i

// Resolves every anchor's href under root that names no address of its
// own against base; other anchors and every other element are left as
// they are. It reads the rendered anchors, never the markdown, so a link
// in a code example stays text. The base is the hosting element's, never
// the content's.
export function resolveLinks(root, base) {
  for (const a of root.querySelectorAll("a[href]")) {
    const href = a.getAttribute("href")
    if (!OWN_ADDRESS.test(href)) a.setAttribute("href", new URL(href, base).href)
  }
}

// What a link is to a CYFR of the origins own, as Prima.Links.kind/2 reads
// one in a line's plain words: a visit's path, "web", or null for any other
// address of this CYFR and for what is no web address.
export function linkKind(href, own) {
  let url
  try { url = new URL(href) } catch { return null }
  if (!["http:", "https:"].includes(url.protocol) || url.username || url.password) return null
  if (!own.some((origin) => new URL(origin).origin === url.origin)) return "web"
  return /^\/visit\/shr_[\w-]+$/.test(url.pathname) && !url.search && !url.hash ? url.pathname : null
}

// Draws root's links as a line of a chat draws its own: a visit moves the
// page to it as the page's own links do, a web address opens apart, and any
// other link, and every picture, is its words alone.
export function tellLinks(root, own) {
  for (const img of root.querySelectorAll("img")) img.replaceWith(img.alt)
  for (const a of root.querySelectorAll("a")) {
    const kind = linkKind(a.getAttribute("href"), own)
    if (kind === null) {
      a.replaceWith(...a.childNodes)
    } else if (kind === "web") {
      a.target = "_blank"
      a.rel = "noopener noreferrer"
      a.title = a.href
      a.dataset.link = "web"
    } else {
      a.removeAttribute("target")
      a.setAttribute("href", kind)
      a.dataset.phxLink = "redirect"
      a.dataset.phxLinkState = "push"
      a.dataset.link = "visit"
    }
  }
}

const MarkdownContent = {
  mounted() { this._render() },
  updated() { this._render() },
  _render() {
    const raw = this.el.getAttribute("data-raw-content")
    if (!raw) return
    try {
      this.el.innerHTML = cleanHTML(parseMarkdown(raw, {flow: this.el.hasAttribute("data-flow")}))
      const base = this.el.getAttribute("data-link-base")
      if (base) resolveLinks(this.el, base)
      const own = this.el.getAttribute("data-own")
      if (own) tellLinks(this.el, own.split(" "))
    } catch (e) {
      console.error('[MarkdownContent] render failed:', e)
    }
  }
}

export default MarkdownContent
