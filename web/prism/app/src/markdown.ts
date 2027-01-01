// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What an Aqua, a tile or a file says in Markdown, drawn. It is read into
// a tree of the few things there are here, and each is made as an element:
// no HTML is read at all, so markup in a message is shown as its letters.
// A link is a button that asks the kernel: nothing here has an address a
// browser would follow, and an image of a page elsewhere is a link to it.

import { type Child, button, copyButton, el } from "./dom.ts";

export type Inline = string | { t: "strong" | "em" | "del"; in: Inline[] } | { t: "code"; text: string } | { t: "link"; url: string; in: Inline[] } | { t: "break" };
export type Block =
  | { t: "p"; in: Inline[] }
  | { t: "heading"; level: number; in: Inline[] }
  | { t: "code"; text: string }
  | { t: "quote"; in: Block[] }
  | { t: "list"; from: number | undefined; items: { done?: boolean; in: Block[] }[] }
  | { t: "table"; head: Inline[][]; rows: Inline[][][] }
  | { t: "rule" };

/** How deep a quote or a list is read into. What is deeper is text. */
const DEPTH = 12;
/** How many marks wait to be closed at once. One more is the letters it is. */
const WAITING = 32;
/** The longest address a link has. */
export const URL_LENGTH = 2048;

/** `text` as the address of a web page, with no one's name in it, or nothing. */
export function address(text: string): string | undefined {
  if (text.length > URL_LENGTH || !/^https?:\/\/[^\s/\\?#][^\s]*$/i.test(text) || !URL.canParse(text)) return undefined;
  const url = new URL(text);
  return url.username === "" && url.password === "" ? url.href : undefined;
}

// ── lines ────────────────────────────────────────────────────

// Of tildes, a fence says anything behind them. Of backticks, no other backtick: that is code in a line.
const FENCE = /^ {0,3}(?:(`{3,})[^`]*$|(~{3,}))/;
const fenceOf = (line: string) => FENCE.exec(line)?.slice(1).find(Boolean);
const HEADING = /^ {0,3}(#{1,6})(?:[ \t]([^]*))?$/;
const RULE = /^ {0,3}(?:(?:\*[ \t]*){3,}|(?:-[ \t]*){3,}|(?:_[ \t]*){3,})$/;
const QUOTE = /^ {0,3}> ?/;
const ITEM = /^( {0,3})([-*+]|\d{1,9}[.)])( {1,4}|$)([^]*)$/;
const DIVIDER = /^ {0,3}\|?[ \t]*:?-+:?[ \t]*(?:\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*$/;
const blank = (line: string) => line.trim() === "";
/** `text` without the run of any of `letters` at its end. Written out: a pattern would try every run there is. */
export function untrailed(text: string, letters: string): string {
  let end = text.length;
  while (end > 0 && letters.includes(text[end - 1] as string)) end--;
  return text.slice(0, end);
}
const indent = (line: string) => line.length - line.trimStart().length;

export function read(markdown: string): Block[] {
  return blocks(markdown.replace(/\r\n?/g, "\n").replace(/\t/g, "    ").split("\n"), 0);
}

function blocks(lines: string[], deep: number): Block[] {
  const made: Block[] = [];
  let at = 0;
  let words: string[] = [];
  const close = () => {
    if (words.length > 0) made.push({ t: "p", in: inline(words.join("\n").trim()) });
    words = [];
  };
  while (at < lines.length) {
    const line = lines[at] as string;
    const fence = fenceOf(line);
    if (fence) {
      close();
      const from = ++at;
      const ends = new RegExp(`^ {0,3}${fence[0] === "~" ? "~" : "`"}{${fence.length},}[ \\t]*$`);
      while (at < lines.length && !ends.test(lines[at] as string)) at++;
      made.push({ t: "code", text: lines.slice(from, at++).join("\n") });
      continue;
    }
    if (blank(line)) {
      close();
      at++;
      continue;
    }
    const heading = HEADING.exec(line);
    if (heading) {
      close();
      const said = untrailed(heading[2] ?? "", " ");
      const unclosed = untrailed(said, "#");
      // Marks that close it stand apart from what it says: `C#` is a name.
      made.push({ t: "heading", level: (heading[1] as string).length, in: inline((unclosed === "" || unclosed.endsWith(" ") ? unclosed : said).trim()) });
      at++;
      continue;
    }
    if (RULE.test(line)) {
      close();
      made.push({ t: "rule" });
      at++;
      continue;
    }
    if (QUOTE.test(line) && deep < DEPTH) {
      close();
      const inside: string[] = [];
      for (; at < lines.length && QUOTE.test(lines[at] as string); at++) inside.push((lines[at] as string).replace(QUOTE, ""));
      made.push({ t: "quote", in: blocks(inside, deep + 1) });
      continue;
    }
    if (ITEM.test(line) && deep < DEPTH) {
      close();
      const [list, next] = listed(lines, at, deep);
      made.push(list);
      at = next;
      continue;
    }
    if (words.length === 0 && line.includes("|") && DIVIDER.test(lines[at + 1] ?? "") && cells(line).length === cells(lines[at + 1] as string).length) {
      const head = cells(line).map(inline);
      const rows: Inline[][][] = [];
      for (at += 2; at < lines.length && !blank(lines[at] as string) && (lines[at] as string).includes("|"); at++) {
        rows.push(cells(lines[at] as string).slice(0, head.length).map(inline));
      }
      made.push({ t: "table", head, rows });
      continue;
    }
    words.push(line);
    at++;
  }
  close();
  return made;
}

/** The list that begins at `from`, and the line after it. */
function listed(lines: string[], from: number, deep: number): [Block, number] {
  const first = ITEM.exec(lines[from] as string)?.[2] as string;
  const ordered = /\d/.test(first);
  const kind = first.at(-1);
  const items: { done?: boolean; in: Block[] }[] = [];
  let at = from;
  while (at < lines.length) {
    const [, before = "", marker, gap = "", rest = ""] = ITEM.exec(lines[at] as string) ?? [];
    if (!marker || marker.at(-1) !== kind || /\d/.test(marker) !== ordered || RULE.test(lines[at] as string)) break;
    const width = before.length + marker.length + Math.max(1, gap.length);
    const inside = [rest];
    for (at++; at < lines.length; at++) {
      const line = lines[at] as string;
      if (blank(line)) {
        // Blank lines stay inside where what follows them does.
        const from = at;
        while (at < lines.length && blank(lines[at] as string)) at++;
        if (at === lines.length || indent(lines[at] as string) < width) break;
        inside.push(...Array<string>(at - from).fill(""));
        at--;
      } else if (indent(line) >= width) inside.push(line.slice(width));
      else if (ITEM.test(line) || HEADING.test(line) || FENCE.test(line) || QUOTE.test(line) || blank(lines[at - 1] as string)) break;
      else inside.push(line.trimStart());
    }
    while (at < lines.length && blank(lines[at] as string)) at++;
    const task = /^\[([ xX])\] +/.exec(rest);
    if (task) inside[0] = rest.slice(task[0].length);
    items.push({ ...(task ? { done: task[1] !== " " } : {}), in: blocks(inside, deep + 1) });
  }
  return [{ t: "list", from: ordered ? Number.parseInt(first, 10) : undefined, items }, at];
}

/** A table's line in its cells. A bar behind a backslash is a letter. */
function cells(line: string): string[] {
  const inside = line.trim().replace(/^\|/, "").replace(/(?<!\\)\|$/, "");
  return inside.split(/(?<!\\)\|/).map((cell) => cell.trim().replaceAll("\\|", "|"));
}

// ── what is in a line ────────────────────────────────────────

/** An address as it stands in prose (tests of the SDK's links hold the same): it ends at a space or a backslash, and loses what closes a sentence. */
const BARE = /https?:\/\/[^\s\u0085<>`\\]{1,2048}/iy;
const CLOSES = ".,;:!?)]>\"'*_~";
const OPENS = "([<\"'*_~";
/** Whether a word begins at `at`, but for what opens it. An address within a word is letters of the word. */
function begins(text: string, at: number): boolean {
  let before = at - 1;
  while (before >= 0 && OPENS.includes(text[before] as string)) before--;
  return before < 0 || /[\s\u0085|]/.test(text[before] as string);
}
/** Where a link goes: no bracket stands in an address as it is, and no more than a few spaces around one. */
const TO = /\(\s{0,3}<?([^\s<>[\]]*?)>?(?:\s{1,3}(?:"[^"\n]*"|'[^'\n]*'))?\s{0,3}\)/y;
const NAMED = { "**": "strong", __: "strong", "*": "em", _: "em", "~~": "del" } as const;
type Mark = keyof typeof NAMED;
const isWord = (letter: string | undefined) => letter !== undefined && /[\p{L}\p{N}]/u.test(letter);

/**
 * What is in a line. It is read once, left to right: each mark that opens
 * waits in the list of its kind until one closes it, and what never closes
 * is the letters it is.
 */
export function inline(text: string): Inline[] {
  const made: Inline[] = [];
  const opened: { mark: Mark | "["; at: number; image?: boolean }[] = [];
  const waiting = new Map<Mark | "[", number>();
  let letters = "";
  const flush = () => {
    if (letters !== "") made.push(letters);
    letters = "";
  };
  const opens = (mark: Mark | "[", said: string) => {
    flush();
    opened.push({ mark, at: made.length, image: said === "![" });
    waiting.set(mark, (waiting.get(mark) ?? 0) + 1);
    made.push(said);
  };
  /** What was put since the last `mark` that waits, which is over, with every other that opened since. */
  const closes = (mark: Mark | "["): { within: Inline[]; image: boolean } | undefined => {
    flush();
    for (;;) {
      const last = opened.pop();
      if (!last) return undefined;
      waiting.set(last.mark, (waiting.get(last.mark) ?? 1) - 1);
      if (last.mark === mark) return { within: made.splice(last.at).slice(1), image: last.image === true };
    }
  };

  let at = 0;
  while (at < text.length) {
    const letter = text[at] as string;
    if (letter === "\\" && /[!-/:-@[-`{-~]/.test(text[at + 1] ?? "")) {
      letters += text[at + 1];
      at += 2;
      continue;
    }
    if (letter === "\n") {
      letters = untrailed(letters, " ");
      flush();
      made.push({ t: "break" });
      at++;
      continue;
    }
    if (letter === "`") {
      const ticks = (/`+/y.exec(text.slice(at, at + 64)) as RegExpExecArray)[0];
      const ends = text.indexOf(ticks, at + ticks.length);
      if (ends > 0 && text[ends + ticks.length] !== "`") {
        flush();
        const code = text.slice(at + ticks.length, ends).replaceAll("\n", " ");
        // One space at each end is there to part it from its marks.
        const isParted = code.startsWith(" ") && code.endsWith(" ") && untrailed(code, " ") !== "";
        made.push({ t: "code", text: isParted ? code.slice(1, -1) : code });
        at = ends + ticks.length;
      } else {
        letters += ticks;
        at += ticks.length;
      }
      continue;
    }
    if (opened.length < WAITING && (letter === "[" || (letter === "!" && text[at + 1] === "["))) {
      const said = letter === "[" ? "[" : "![";
      opens("[", said);
      at += said.length;
      continue;
    }
    if (letter === "]" && (waiting.get("[") ?? 0) > 0) {
      TO.lastIndex = at + 1;
      // No longer than an address is, so a line of brackets is read no further than that for each.
      const to = text[at + 1] === "(" ? TO.exec(text.slice(0, at + 1 + URL_LENGTH + 256)) : null;
      const url = to ? address(to[1] as string) : undefined;
      if (to && url) {
        const { within, image } = closes("[") as { within: Inline[]; image: boolean };
        // A link has no link in it.
        made.push({ t: "link", url, in: within.length > 0 ? plain(within) : [image ? "Image" : url] });
        at += 1 + to[0].length;
        continue;
      }
      // What is no address of a page stays the letters it is.
      const last = opened.findLastIndex(({ mark }) => mark === "[");
      opened.splice(last, 1);
      waiting.set("[", (waiting.get("[") as number) - 1);
      letters += "]";
      at++;
      continue;
    }
    if (letter === "h" || letter === "H" || letter === "<") {
      const from = letter === "<" ? at + 1 : at;
      BARE.lastIndex = from;
      // Whether there is one is asked first: what stands before it is looked back through for each.
      const stands = BARE.exec(text);
      const [found = ""] = stands && begins(text, from) ? stands : [];
      // One as long as is read may go on: no part of an address is one.
      const bare = found.length < URL_LENGTH ? untrailed(found, CLOSES) : "";
      const url = bare ? address(bare) : undefined;
      if (bare && url && (letter !== "<" || text[from + bare.length] === ">")) {
        flush();
        made.push({ t: "link", url, in: [bare] });
        at = from + bare.length + (letter === "<" ? 1 : 0);
        continue;
      }
    }
    if (letter === "*" || letter === "_" || letter === "~") {
      // Of three that close, the one that opened last closes first.
      const isInner = opened.at(-1)?.mark === letter && text[at + 2] === letter;
      const mark = (text[at + 1] === letter && !isInner ? letter + letter : letter) as Mark;
      if (mark in NAMED) {
        const [before, after] = [text[at - 1], text[at + mark.length]];
        const mayClose = before !== undefined && !/\s/.test(before) && (letter !== "_" || !isWord(after));
        const mayOpen = after !== undefined && !/\s/.test(after) && (letter !== "_" || !isWord(before));
        if (mayClose && (waiting.get(mark) ?? 0) > 0) {
          const { within } = closes(mark) as { within: Inline[] };
          made.push(...(within.length > 0 ? [{ t: NAMED[mark], in: within } as Inline] : [mark + mark]));
        } else if (mayOpen && opened.length < WAITING) opens(mark, mark);
        else letters += mark;
        at += mark.length;
        continue;
      }
    }
    letters += letter;
    at++;
  }
  flush();
  return joined(made);
}

/** `within` with each link in it as its words alone. */
const plain = (within: Inline[]): Inline[] => within.flatMap((part) => (typeof part === "object" && part.t === "link" ? plain(part.in) : typeof part === "object" && "in" in part ? [{ ...part, in: plain(part.in) }] : [part]));

/** Letters beside letters are one text. */
function joined(parts: Inline[]): Inline[] {
  const made: Inline[] = [];
  for (const part of parts) {
    const last = made.at(-1);
    if (typeof part === "string" && typeof last === "string") made[made.length - 1] = last + part;
    else made.push(typeof part === "object" && "in" in part ? { ...part, in: joined(part.in) } : part);
  }
  return made;
}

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
