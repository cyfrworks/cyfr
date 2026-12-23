// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// An answer while it is written (PrismWeb.ThreadPaneLive.writing/1). The
// element holds the text it was drawn with (data-raw-content, data-size its
// bytes), and each `aqua:written` event for it carries what was written
// since: `{id, at, size, text}`, the bytes held before the piece and after
// it. A piece that does not begin where the held text ends, missed or
// repeated, is not added: the view is asked to draw its answers whole
// (`draw_answers`), which updates the element.
//
// What is on the page is at every piece what one parse of the text so far
// makes, by MarkdownContent's own parser and sanitizer, but only the end is
// parsed again: `splitFinished` says which blocks later text can no longer
// change. A finished block is parsed and cleaned once and its nodes stay,
// and so does a selection in them. The one thing that reaches back into a
// finished block is a link definition, which turns an earlier `[name]` into
// a link: as the definitions change, the finished blocks that hold a
// bracket are parsed again, and one whose HTML changed is replaced.

import {Lexer, marked} from "../../vendor/marked.esm.js"
import {cleanHTML, parseLinked} from "./markdown_content.js"

// A link definition its next lines may still complete or lengthen, from a
// block's start to the end of the text: a label not closed yet, or a title
// begun and not closed. Both may run over blank lines.
const OPEN_DEFINITION =
  /^ {0,3}\[(?:\\[\s\S]|[^[\]\\])*(?:$|\]: *(?:\n[ \t]*)?(?:<.*?>|[^<\s]\S*)(?: +(?:\n[ \t]*)?| *\n[ \t]*)(?:"(?:\\[\s\S]|[^"\\])*|'[^']*|\([^()]*)$)/

// The lexer keeps no token for a definition whose name is already defined.
// Holding none, it keeps every one, so the tokens add up to the text.
const NO_LINKS = new Proxy({}, {get: () => undefined, set: () => true})

function blocksOf(text) {
  const lexer = new Lexer({...marked.defaults})
  lexer.tokens.links = NO_LINKS
  return lexer.blockTokens(text, lexer.tokens)
}

// Splits `text` into the blocks no later text can change and the rest. Read
// on whole lines alone, since a line's kind stands once it has ended, a
// block is finished at a blank line after which another block began: until
// then a paragraph may become a heading or a table, a table take a row, a
// list an item or a looser spacing, and a fence is open until its closing
// line. Not finished are a block whose HTML leaves an element open, which
// takes in the blocks up to the one that closes it, and an open definition,
// which takes in all that follows. `closed` says of a group of blocks
// whether its HTML leaves none open.
export function splitFinished(text, closed) {
  const lines = text.slice(0, text.lastIndexOf("\n") + 1)
  const tokens = blocksOf(lines)
  const last = tokens.findLastIndex((token) => token.type !== "space")
  const finished = []
  let start = 0
  let end = 0
  let markup = false
  for (const token of tokens.slice(0, Math.max(last, 0))) {
    if (OPEN_DEFINITION.test(lines.slice(end))) break
    end += token.raw.length
    markup ||= token.type !== "code" && token.raw.includes("<")
    const block = lines.slice(start, end)
    if (/\n[ \t]*\n$/.test(block) && (!markup || closed(block))) {
      finished.push(block)
      start = end
      markup = false
    }
  }
  return {finished, rest: text.slice(start)}
}

// Whether what follows a block's HTML stands beside it, both as the
// sanitizer reads the HTML and as the page reads what the sanitizer gives. A
// letter put after it ends the block's own level: an element left open takes
// it in, and an open table moves it before itself. A form left open lets no
// other begin. Neither reading loads or runs anything.
function closes(block) {
  const {html, open} = parseLinked(block)
  if (open) return false
  const {body} = new DOMParser().parseFromString(`<body>${html}x<form></form>`, "text/html")
  const form = body.lastChild
  if (form.nodeName !== "FORM" || form.hasChildNodes() || !isText(form.previousSibling)) return false
  const template = document.createElement("template")
  template.innerHTML = cleanHTML(html) + "x"
  return isText(template.content.lastChild)
}

const isText = (node) => node?.nodeType === Node.TEXT_NODE

// The sanitized nodes of `html`: never none, so markup the sanitizer removes
// whole still has its place.
function cleanNodes(html) {
  const template = document.createElement("template")
  template.innerHTML = cleanHTML(html)
  if (!template.content.hasChildNodes()) template.content.append("")
  return [...template.content.childNodes]
}

// The text's markup in `el`, which holds nothing else: `blocks`, the
// finished ones, and `rest`, whose nodes are `end`. `links` are the finished
// blocks' definitions and `shown` those what is on the page was parsed with.
class Written {
  constructor(el) {
    this.el = el
    this.blocks = []
    this.rest = ""
    this.end = []
    this.links = {}
    this.shown = {}
    el.replaceChildren()
  }

  add(text) {
    // Two characters may be one line's end; the second may still come.
    this.rest = (this.rest + text).replace(/\r\n|\r(?!$)/g, "\n")
    if (this.blocks.length === 0) this.rest = this.rest.trimStart()

    const blocks = text.includes("\n") ? this.finish() : []
    const {html, links} = parseLinked(this.rest.trimEnd(), {links: this.links})
    const end = cleanNodes(html)
    this.place([...blocks.map((block) => block.nodes), end])
    this.blocks.push(...blocks)
    this.end = end
    this.relink(links)
  }

  // The blocks of the rest that are finished now, taken out of it.
  finish() {
    const {finished, rest} = splitFinished(this.rest, closes)
    this.rest = rest
    return finished.map((raw) => {
      const before = this.links
      const {html, links} = parseLinked(raw, {links: before, later: this.shown})
      this.links = links
      return {raw, before, html, nodes: cleanNodes(html)}
    })
  }

  // Puts `groups` of nodes in place of the end's, whose first nodes stay as
  // long as they are the same, so what is selected in them is.
  place(groups) {
    const old = this.end
    let kept = 0
    let same = true
    for (const nodes of groups) {
      nodes.forEach((node, n) => {
        same &&= kept < old.length && old[kept].isEqualNode(node)
        if (same) nodes[n] = old[kept++]
      })
    }
    for (const node of old.slice(kept)) node.remove()
    this.el.append(...groups.flat().slice(kept))
  }

  // Parses the finished blocks that may refer to a definition again, when
  // the definitions changed.
  relink(links) {
    if (JSON.stringify(links) === JSON.stringify(this.shown)) return
    this.shown = links
    for (const block of this.blocks) {
      if (!block.raw.includes("[")) continue
      const {html} = parseLinked(block.raw, {links: block.before, later: links})
      if (html === block.html) continue
      const nodes = cleanNodes(html)
      block.nodes[0].before(...nodes)
      for (const node of block.nodes) node.remove()
      Object.assign(block, {html, nodes})
    }
  }
}

const WritingContent = {
  mounted() {
    this.begin()
    this.handleEvent("aqua:written", (piece) => {
      if (piece.id !== this.el.id) return
      if (piece.at !== this.size) return this.pushEvent("draw_answers", {})
      this.size = piece.size
      this.write(piece.text)
    })
  },
  updated() { this.begin() },
  begin() {
    this.size = Number(this.el.dataset.size)
    this.written = new Written(this.el)
    this.write(this.el.dataset.rawContent)
  },
  write(text) {
    try {
      this.written.add(text)
    } catch (e) {
      console.error("[WritingContent] render failed:", e)
    }
  }
}

export default WritingContent
