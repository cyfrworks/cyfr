// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// An answer while it is written (PrismWeb.ThreadPaneLive.writing/1). The
// element is drawn with the text there was (data-raw-content, data-size its
// bytes), and each `aqua:written` event for it carries what was written
// since: `{id, at, size, text}`, the bytes held before the piece and after
// it. A piece that does not begin where the held text ends, after one was
// missed or repeated, is not added: the view is asked for its answers whole
// (`draw_answers`), and sends each as a piece that begins at 0.
//
// The text is read whole at every piece, by MarkdownContent's own parser,
// so what is on the page is what one parse of it makes. Only the blocks
// from the first that changed are rendered, cleaned and put in the page:
// the nodes of those before it stay, and so does what is selected in them.
// A link definition may turn an earlier `[name]` into a link, and raw HTML
// may reach over the blocks after it, so all is drawn again as the
// definitions change, and at every piece of an answer that holds raw HTML.

import {marked} from "../../vendor/marked.esm.js"
import {blocksHTML, cleanHTML, readBlocks} from "./markdown_content.js"

function holdsHTML(blocks) {
  let found = false
  marked.walkTokens(blocks, (token) => { found ||= token.type === "html" })
  return found
}

const WritingContent = {
  mounted() {
    this.el.replaceChildren()
    // The blocks on the page, each with its nodes, and the link definitions
    // they were rendered with.
    this.drawn = []
    this.links = "{}"
    this.begin()
    this.handleEvent("aqua:written", (piece) => {
      if (piece.id !== this.el.id) return
      if (piece.at !== 0 && piece.at !== this.size) return this.pushEvent("draw_answers", {})
      this.text = piece.at === 0 ? piece.text : this.text + piece.text
      this.size = piece.size
      this.draw()
    })
  },
  updated() { this.begin() },
  begin() {
    this.text = this.el.dataset.rawContent
    this.size = Number(this.el.dataset.size)
    this.draw()
  },
  draw() {
    try {
      const raw = this.text.trim()
      const blocks = readBlocks(raw)
      const links = JSON.stringify(blocks.links)
      const parts = holdsHTML(blocks)
        ? [{raw, blocks}]
        : blocks.map((block) => ({raw: block.raw, blocks: [block]}))

      let kept = 0
      if (links === this.links) while (kept < parts.length && this.drawn[kept]?.raw === parts[kept].raw) kept++
      for (const {nodes} of this.drawn.splice(kept)) for (const node of nodes) node.remove()
      for (const part of parts.slice(kept)) {
        const template = document.createElement("template")
        template.innerHTML = cleanHTML(blocksHTML(part.blocks))
        this.drawn.push({raw: part.raw, nodes: [...template.content.childNodes]})
        this.el.append(template.content)
      }
      this.links = links
    } catch (e) {
      console.error("[WritingContent] render failed:", e)
    }
  }
}

export default WritingContent
