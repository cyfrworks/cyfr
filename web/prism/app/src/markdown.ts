// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What an Aqua, a tile or a file says in Markdown, drawn. It is read into
// a tree (`shared/src/markdown.ts`), and each thing of it is made as an
// element: no HTML is read at all, so markup in a message is shown as its
// letters. A link is a button that asks the kernel: nothing here has an
// address a browser would follow, and an image of a page elsewhere is a link
// to it.

import { type Block, type Inline, read } from "../../shared/src/markdown.ts";
import { type Child, button, copyButton, el } from "./dom.ts";

// ── drawn ────────────────────────────────────────────────────

/** What a link and a piece of code ask for when they are pressed. */
export interface Asks {
  open(url: string): void;
  copy(text: string): void;
}

/**
 * `markdown`, drawn. Without `asks` it asks the kernel for nothing: a link
 * is its words with its address beside them, and code has no way to copy it.
 */
export const drawn = (markdown: string, asks?: Asks): HTMLElement[] => read(markdown).map((block) => drawBlock(block, asks));

function drawBlock(block: Block, asks: Asks | undefined): HTMLElement {
  const words = (parts: Inline[]) => parts.map((part) => drawInline(part, asks));
  switch (block.t) {
    case "p":
      return el("p", {}, ...words(block.in));
    case "heading":
      // A page has its own headings above whatever is said in it.
      return el(`h${Math.min(6, block.level + 2)}` as "h3", {}, ...words(block.in));
    case "code":
      return el("div", { class: "code" }, el("pre", {}, el("code", {}, block.text)), asks && copyButton("Copy this code", () => asks.copy(block.text)));
    case "quote":
      return el("blockquote", {}, ...block.in.map((part) => drawBlock(part, asks)));
    case "list": {
      const items = block.items.map(({ done, in: within }) => {
        const [first, ...rest] = within;
        // What a short item says stands in it, with no paragraph around it.
        const said: Child[] = first?.t === "p" ? words(first.in) : first ? [drawBlock(first, asks)] : [];
        const mark = done === undefined ? [] : [el("span", { class: "task", role: "img", "aria-label": done ? "Done" : "To do" }, done ? "☑ " : "☐ ")];
        return el("li", {}, ...mark, ...said, ...rest.map((part) => drawBlock(part, asks)));
      });
      return block.from === undefined ? el("ul", {}, ...items) : el("ol", { start: String(block.from) }, ...items);
    }
    case "table": {
      const row = (tag: "th" | "td", of: Inline[][]) => el("tr", {}, ...of.map((cell) => el(tag, {}, ...words(cell))));
      return el("div", { class: "wide" }, el("table", {}, el("thead", {}, row("th", block.head)), el("tbody", {}, ...block.rows.map((cells) => row("td", cells)))));
    }
    case "rule":
      return el("hr");
  }
}

function drawInline(part: Inline, asks: Asks | undefined): Child {
  if (typeof part === "string") return part;
  switch (part.t) {
    case "break":
      return el("br");
    case "code":
      return el("code", {}, part.text);
    case "link":
      if (!asks) return el("span", { class: "link-said" }, ...part.in.map((within) => drawInline(within, asks)), ` (${part.url})`);
      return button("", () => asks.open(part.url), { class: "link", title: part.url }).appendChild(el("span", {}, ...part.in.map((within) => drawInline(within, asks)))).parentElement as HTMLElement;
    default:
      return el(part.t, {}, ...part.in.map((within) => drawInline(within, asks)));
  }
}
