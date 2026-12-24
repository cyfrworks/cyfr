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
// Aqua may have written, which are read by rules of their own
// (parseShared). A message keeps each of its line breaks; an element marked
// data-flow holds prose wrapped at its source, whose single line breaks are
// spaces, so its paragraphs flow to the width they are read at.

import {marked, Marked} from "../../vendor/marked.esm.js"
import DOMPurify from "../../vendor/purify.es.mjs"
import hljs from "../../vendor/highlight.min.js"

const HTML_ESCAPES = {"&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"}

function escapeHTML(text) {
  return text.replace(/[&<>"']/g, (c) => HTML_ESCAPES[c])
}

// A fence that names no language is drawn plain: what it holds may be
// prose, which a guessed language would colour as code.
function highlighted(text, lang) {
  if (!lang) return escapeHTML(text)
  if (hljs.getLanguage(lang)) return hljs.highlight(text, {language: lang}).value
  return hljs.highlightAuto(text).value
}

// `text` with each character reference as the character it stands for, once,
// as Markdown means it and a page draws it. marked leaves them as written.
function meant(text) {
  return text.replace(/&(?:#\d{1,7}|#x[\da-f]{1,6}|[a-z][a-z\d]*);/gi, (reference) => {
    const one = document.createElement("span")
    one.innerHTML = reference
    return one.textContent
  })
}

// Configure marked's renderer once, through marked.use.
let markedConfigured = false
function ensureMarkedConfig() {
  if (markedConfigured) return
  markedConfigured = true
  marked.use({
    breaks: true,
    renderer: {
      code({ text, lang }) {
        return `<pre><code class="hljs${lang ? ` language-${lang}` : ""}">${highlighted(text, lang)}</code></pre>`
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

// An address whose host reads one way: no sign-in before it, and no
// backslash, space or control character anywhere.
const ONE_READING = /^https?:\/\/(\[[^\]/]*\]|[^:[\]/?#@\\]+)(?::\d*)?(?:[/?#][^\\\s\p{Cc}]*)?$/iu
const VISIT = /^\/visit\/shr_[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/

// What a link is to a CYFR of the origins own: a visit's path, where it is
// written as one of them and a share's visit after it; "web", for an address
// of another host; null for any other. Never looser than Prima.Links.kind/2,
// which reads a line's plain words: a host a browser reads otherwise than it
// is written is null here.
export function linkKind(href, own) {
  const host = ONE_READING.exec(href)?.[1].toLowerCase()
  const named = (host) => host.replace(/\.$/, "")
  if (!host || !named(host) || !URL.canParse(href) || new URL(href).hostname !== host) return null
  const origin = own.find((origin) => href.startsWith(origin) && VISIT.test(href.slice(origin.length)))
  if (origin) return href.slice(origin.length)
  return own.some((origin) => named(new URL(origin).hostname) === named(host)) ? null : "web"
}

// The words of a run of marked's tokens as a page draws them, without their
// formatting.
function wordsOf(tokens) {
  return tokens.map((token) => (token.tokens ? wordsOf(token.tokens) : meant(token.text ?? ""))).join("")
}

// Whether a link of these tokens may lead to href: words that hold a web
// address must be that very one, and any others may.
function leadTo(tokens, href) {
  const words = wordsOf(tokens)
  return !/https?:\/\//i.test(words) || (URL.canParse(words) && new URL(words).href === new URL(href).href)
}

// The parse step for words another person's Aqua may have written, in a CYFR
// of the origins own. Raw HTML is no markup but its words, a picture is its
// description, and a link is drawn as a line of plain words draws its own: a
// visit moves the page to it, a web address opens apart, and any other is
// its words alone, as is one whose words are another address. In the result
// a web link's address is the writer's, and no class or other address is.
export function parseShared(raw, own) {
  return new Marked({
    breaks: true,
    tokenizer: { html: () => undefined, tag: () => undefined },
    renderer: {
      code: ({ text, lang }) => `<pre><code class="hljs">${highlighted(text, lang)}</code></pre>`,
      image({ tokens }) { return this.parser.parseInline(tokens) },
      link({ href: written, tokens }) {
        const text = this.parser.parseInline(tokens)
        const href = meant(written)
        const kind = linkKind(href, own)
        if (kind === null || !leadTo(tokens, href)) return text
        if (kind !== "web")
          return `<a href="${kind}" data-phx-link="redirect" data-phx-link-state="push" data-link="visit">${text}</a>`
        const to = escapeHTML(href)
        return `<a href="${to}" title="${to}" target="_blank" rel="noopener noreferrer" data-link="web">${text}</a>`
      }
    }
  }).parse(raw)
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

const MarkdownContent = {
  mounted() { this._render() },
  updated() { this._render() },
  _render() {
    const raw = this.el.getAttribute("data-raw-content")
    if (!raw) return
    try {
      const own = this.el.getAttribute("data-own")
      this.el.innerHTML = cleanHTML(
        own ? parseShared(raw, own.split(" ")) : parseMarkdown(raw, {flow: this.el.hasAttribute("data-flow")})
      )
      const base = this.el.getAttribute("data-link-base")
      if (base) resolveLinks(this.el, base)
    } catch (e) {
      console.error('[MarkdownContent] render failed:', e)
    }
  }
}

export default MarkdownContent
