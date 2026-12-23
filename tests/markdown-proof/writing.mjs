// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The hook of an answer being written
// (apps/cyfr/assets/js/hooks/writing_content.js) in Chromium, beside the
// markdown hook that draws the finished one. The page stands in for
// LiveView: it draws the element as markup with the text the server holds,
// sends the hook each piece as `aqua:written`, and answers `draw_answers`
// with the whole text as a piece that begins at 0. Checked: after every
// piece the element holds what the markdown hook makes of the text so far,
// for texts of every kind of block cut everywhere and for random ones; a
// page that opens or comes back in the middle, a missed piece and a repeated
// one end in the same; a link has the address and title its text says; a
// selection in a part that did not change stays; no markup offered runs. The
// time of an update is measured and recorded, not checked. Writes
// writing.json to /out and exits non-zero on a mismatch.

import { readFileSync, writeFileSync } from "node:fs";
import { chromium } from "../browser/lib.mjs";

const ORIGIN = "http://markdown.test";
const ASSETS = "/assets";
const SERVED = /^\/(js\/hooks|vendor)\/[\w.-]+\.(m?js)$/;

const PAGE = `<!doctype html>
<meta charset="utf-8">
<div id="host"></div>
<div id="page"></div>
<script type="module">
  import MarkdownContent from "/js/hooks/markdown_content.js";
  import WritingContent from "/js/hooks/writing_content.js";
  const bytes = (text) => new TextEncoder().encode(text).length;
  const escaped = (text) => text.replace(/[&<>"]/g, (c) => "&#" + c.charCodeAt(0) + ";");
  const markup = (id, text) =>
    '<div id="' + id + '" data-raw-content="' + escaped(text) + '" data-size="' + bytes(text) + '"></div>';
  const host = document.getElementById("host");
  window.wholeOf = (text) => {
    host.innerHTML = markup("whole", text.trim());
    const el = host.firstChild;
    Object.assign(Object.create(MarkdownContent), {el}).mounted();
    return el.innerHTML;
  };

  // The view's side of one answer: the text it holds, and what it sent.
  const page = document.getElementById("page");
  let el, held, hook, heard;
  window.asked = 0;
  window.back = () => {
    const drawn = document.createElement("template");
    drawn.innerHTML = markup("answer", held);
    for (const {name, value} of drawn.content.firstChild.attributes) el.setAttribute(name, value);
    hook.updated();
  };
  window.open_ = (text) => {
    held = text;
    page.innerHTML = markup("answer", held);
    el = page.firstChild;
    hook = Object.assign(Object.create(WritingContent), {
      el,
      handleEvent: (name, callback) => { if (name === "aqua:written") heard = callback; },
      pushEvent: (name) => {
        if (name !== "draw_answers") throw new Error("asked " + name);
        window.asked++;
        heard({id: el.id, at: 0, size: bytes(held), text: held});
      },
    });
    hook.mounted();
  };
  window.piece = (text, {lost = false, times = 1} = {}) => {
    const at = bytes(held);
    held += text;
    const event = {id: el.id, at, size: bytes(held), text};
    for (let n = 0; n < (lost ? 0 : times); n++) heard(event);
  };
  window.other = (text) => heard({id: "another", at: 0, size: bytes(text), text});
  window.shown = () => el.innerHTML;
  window.held = () => held;
  // The first difference, if the pieces of the text ever show another page
  // than the text so far does.
  window.write = (pieces) => {
    window.open_("");
    for (const piece of pieces) {
      window.piece(piece);
      const [is, should] = [window.shown(), window.wholeOf(held)];
      if (is !== should) return {held, is, should};
    }
    return null;
  };
  window.ready = true;
</script>`;

// Texts whose earlier part a later one changes, and every kind of block.
const TEXTS = {
  "a heading made of the lines above it": "One\nline\n---\n\nTwo\n===\n\nafter\n\n---\n\nend",
  "a list that loosens and takes items late":
    "- one\n- two\n\n- three\n\n  more of three\n\n  - inner\n\n    ```js\n    const a = 1\n    ```\n\nafter\n\n1. a\n\n2. b\n\n2 is no item\n\n3. c\n",
  "a table, its rows, and lines that look like one":
    "a | b\n--- | ---\n1 | 2\n3 | 4\n\nafter\n\na | b\n--- | --x\n\ntext\nc | d\n:-- | --:\n5 | 6\n\nend",
  "a fence with blank lines, and one of tildes":
    "Here:\n```js\nconst a = 1\n\n# not a heading\n\n[r]: /not\n```\n\nafter [r]\n\n~~~\n```\n\n~~~\n\nend",
  "indented code": "text\n\n    one\n\n    two\n\nafter\n",
  "a link definition after its links":
    "See [the notes][n], [n] and ![pic][n].\n\n- [n] in a list\n\n`[n]`\n\nmore\n\n[n]: /notes \"The\nnotes\"\n[n]: /second\n\nend [n]\n",
  "a definition whose label or title runs on":
    "[a\n\nb] [c]\n\n[c]: /c\n\"a title\n\nthat runs\n\non\"\n\nafter [c]\n\n[d]: /d (never closed\n\nend [d]\n",
  "definitions in a list and a quote": "[q] [l]\n\n- [l]: /l\n  text\n\n> [q]: /q\n> text\n\nend [l] [q]\n",
  "HTML left open over blocks":
    "before\n\n<details><summary>s</summary>\n\nbody *it*\n\n- a\n\n</details>\n\nafter\n\n<b>bold\n\nstill?\n\n</b>\n\nend\n",
  "a comment, a pre and a table in HTML":
    "a\n\n<!-- one\n\ntwo -->\n\nb\n\n<pre>\n\nx\n\n</pre>\n\nc\n\n<table><tr><td>\n\nd\n\n</td></tr></table>\n\ne\n",
  "what the sanitizer removes":
    "a\n\n<script>window.ran = true\n\nwindow.ran = true</script>\n\nb\n\n<img src=\"x.png\" onerror=\"window.ran = true\">\n\n[x](javascript:window.ran=true)\n\n<form><input value=\"a\">\n\n<button>b</button></form>\n\n<iframe src=\"/y\"></iframe>\n\n<svg><script>window.ran = true</script></svg>\n\nend\n",
  "a quote": "> one\nlazy\n\n> two\n>\n> - a\n>\n>   b\n\nend",
  "line ends of two characters": "one\r\ntwo\r\n\r\n- a\r\n- b\r\n\r\nend\r\n",
  "space before and after": "\n\n  text \n\n more  \n\n",
  "letters of more than one byte": "héllo 👋\n\n- 日本\n\nend ✓\n",
};

// What random texts are put together from.
const PARTS = ["a", "word ", "\n", "\n", "\n\n", "\n\n", "\n\n", "- ", "* ", "1. ", "2) ", "  ", "    ", "\t", "# ",
  "---", "===", "```", "```js", "~~~", "|", "a | b", "\n--- | ---\n", "> ", "[r]", "[r]: /u\n", "[x][r]", "[r]:", "]",
  "[", "(", ")", "\"", "'", "*", "**", "_", "`", "\\", "<div>", "</div>", "<b>", "</b>", "<a>", "<p>", "</p>", "<!--", "-->",
  "<details>", "</details>", "<table>", "<td>", "</table>", "<svg>", "<title>", "</title>", "<form>", "</form>", "<br>",
  "http://e.com", "!", "&amp;", "<pre>", "</pre>", "- [ ] ", "\r\n"];

// The same every run: a failing text is found again.
function random(seed) {
  return () => {
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function randomPieces(next) {
  return Array.from({ length: 4 + Math.floor(next() * 30) }, () => PARTS[Math.floor(next() * PARTS.length)]);
}

const RANDOM_TEXTS = 4000;

// A long answer as a model writes one, `size` bytes of it, and the time of
// one more word at its end: the hook's own work and the layout after it.
const PARAGRAPH = "The driver writes each line as it was read, and the holder keeps the **latest** piece until the `reader` asks for more. See [the notes](https://example.com/a) for the rest of it.\n\n- one item\n- another item with some words\n\n";
const CODE = "```js\n" + Array.from({ length: 40 }, (_, i) => `const value${i} = await read({id: ${i}, name: "row ${i}"}) // keep`).join("\n") + "\n```\n\n";

const browser = await chromium.launch({ channel: "chromium" });
const results = [];
let failed = 0;
const check = (name, ok, detail) => {
  if (!ok) failed++;
  results.push({ name, ok, ...(ok ? {} : { detail }) });
  console.log(`${ok ? "ok" : "FAIL"}: ${name}${ok ? "" : `\n  ${JSON.stringify(detail)}`}`);
};
const timings = [];
try {
  const page = await browser.newPage();
  const errors = [];
  page.on("console", (message) => {
    // The page's modules are served; an image a text names is not.
    const from = URL.parse(message.location().url);
    const missing = from?.origin === ORIGIN && !SERVED.test(from.pathname);
    if (message.type() === "error" && !missing) errors.push(message.text());
  });
  page.on("pageerror", (error) => errors.push(String(error)));
  await page.route(`${ORIGIN}/**`, (route) => {
    const path = new URL(route.request().url()).pathname;
    if (path === "/") return route.fulfill({ contentType: "text/html", body: PAGE });
    if (!SERVED.test(path)) return route.fulfill({ status: 404, body: "" });
    return route.fulfill({ contentType: "text/javascript", body: readFileSync(`${ASSETS}${path}`) });
  });
  await page.goto(`${ORIGIN}/`);
  await page.waitForFunction(() => window.ready === true, null, { timeout: 30_000 });

  for (const [name, text] of Object.entries(TEXTS)) {
    const letters = await page.evaluate((t) => window.write([...t]), text);
    check(`${name}, letter by letter`, !letters, letters);
    // Opened, or come back to, at each letter, with the rest in one piece.
    // Markup knows no half of a line's end.
    const middle = await page.evaluate((t) => {
      const letters = [...t];
      for (let n = 0; n <= letters.length; n++) {
        const [head, tail] = [letters.slice(0, n).join(""), letters.slice(n).join("")];
        if (head.endsWith("\r")) continue;
        for (const way of ["opened", "back"]) {
          window.open_(way === "opened" ? head : head.slice(0, head.length / 2));
          if (way === "back") { window.piece(head.slice(head.length / 2), { lost: true }); window.back(); }
          if (window.shown() !== window.wholeOf(head)) return { way, head, is: window.shown() };
          window.piece(tail);
          if (window.shown() !== window.wholeOf(t)) return { way, head, tail, is: window.shown() };
        }
      }
      return null;
    }, text);
    check(`${name}, opened and come back to in the middle`, !middle, middle);
  }

  const next = random(20);
  const texts = Array.from({ length: RANDOM_TEXTS }, () => randomPieces(next));
  const wrong = await page.evaluate((all) => all.map((pieces) => window.write(pieces)).filter(Boolean).slice(0, 3), texts);
  check(`${RANDOM_TEXTS} random texts, piece by piece`, wrong.length === 0, wrong);

  const missed = await page.evaluate(() => {
    window.open_("one\n\ntw");
    window.piece("o\n\nthr", { lost: true });
    window.piece("ee");
    const lost = { is: window.shown(), should: window.wholeOf(window.held()), asked: window.asked };
    window.piece("\n\nfour", { times: 2 });
    const twice = { is: window.shown(), should: window.wholeOf(window.held()), asked: window.asked };
    window.other("not of this answer");
    return { lost, twice, last: window.shown() };
  });
  check("a missed piece is asked for and shown", missed.lost.is === missed.lost.should && missed.lost.asked === 1, missed);
  check("a repeated piece is shown once", missed.twice.is === missed.twice.should && missed.twice.asked === 2, missed);
  check("another answer's piece changes nothing", missed.last === missed.twice.is, missed);

  const selected = await page.evaluate(() => {
    window.open_("First part.\n\nSecond part.\n\nT");
    window.piece("he e");
    const range = document.createRange();
    range.selectNodeContents(document.querySelector("#answer p:nth-of-type(2)"));
    getSelection().removeAllRanges();
    getSelection().addRange(range);
    for (const piece of ["nd", " of it.\n\n", "- a\n", "- b\n\nmore\n\n", "end"]) window.piece(piece);
    const written = getSelection().toString();
    window.piece(" twice", { times: 2 });
    window.piece(" lost", { lost: true });
    window.piece(" and on");
    return { written, sentAgain: getSelection().toString(), end: document.querySelector("#answer").lastElementChild.textContent };
  });
  check("text selected in a part that did not change stays selected", selected.written === "Second part.", selected);
  check("and as the answer is sent whole again", selected.sentAgain === "Second part." && selected.end === "end twice lost and on", selected);

  // Said by hand, so not the two hooks' agreement alone.
  const LINK = { href: "/a?q=1&sort=2", title: "Rock & Roll", text: "x & y" };
  for (const [name, text] of [
    ["a link", '[x & y](/a?q=1&amp;sort=2 "Rock &amp; Roll")'],
    ["a link defined after it", '[x & y][r]\n\nmore\n\n[r]: /a?q=1&sort=2 "Rock & Roll"\n'],
  ]) {
    const link = await page.evaluate((t) => {
      window.open_("");
      for (const letter of t) window.piece(letter);
      const a = document.querySelector("#answer a");
      return a && { href: a.getAttribute("href"), title: a.title, text: a.textContent };
    }, text);
    check(`${name} has the address and title its text says`, JSON.stringify(link) === JSON.stringify(LINK), link);
  }

  const ran = await page.evaluate(() => window.ran === true);
  check("nothing the texts offered ran", !ran);
  check("no console error", errors.length === 0, errors);

  for (const [name, unit] of [["prose", PARAGRAPH], ["prose and code", PARAGRAPH + CODE]]) {
    for (const kb of [3, 10, 30, 60]) {
      const text = unit.repeat(Math.ceil((kb * 1024) / unit.length)).slice(0, kb * 1024);
      const [before, after] = await page.evaluate((t) => {
        const median = (update) => {
          const times = Array.from({ length: 41 }, (_, n) => {
            const start = performance.now();
            update(n);
            void document.body.offsetHeight;
            return performance.now() - start;
          });
          return times.sort((a, b) => a - b)[20];
        };
        document.getElementById("page").innerHTML = "";
        const parsedWhole = median((n) => window.wholeOf(`${t} w${n}`));
        document.getElementById("host").innerHTML = "";
        window.open_(t);
        return [parsedWhole, median((n) => window.piece(` w${n}`))];
      }, text);
      timings.push({ name, kb, wholeMs: before, pieceMs: after });
      console.log(`time: ${name} ${kb} KB, one update: parsed whole ${before.toFixed(1)} ms, one piece ${after.toFixed(1)} ms`);
    }
  }
} finally {
  await browser.close();
}

writeFileSync("/out/writing.json", JSON.stringify({ browser: "chromium", results, timings }, null, 2));
console.log(failed ? `${failed} check(s) failed` : `all ${results.length} checks passed`);
process.exit(failed ? 1 : 0);
