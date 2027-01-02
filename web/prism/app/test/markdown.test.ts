// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What Markdown becomes on a screen, and what nothing in it becomes: a
// handler, an address a browser follows, an element that loads or runs.

import assert from "node:assert/strict";
import { test } from "node:test";

import { address, inline, read } from "../../shared/src/markdown.ts";
import { drawn } from "../src/markdown.ts";
import { Page, page } from "./page.ts";

/** `markdown` as it is drawn, in letters: `<tag class>` and what is in it. */
function shown(markdown: string): string {
  page();
  const spell = (part: Page | string): string => (typeof part === "string" ? part : `<${part.tagName}>${part.children.map(spell).join("")}</${part.tagName}>`);
  return (drawn(markdown, { open() {}, copy() {} }) as unknown as Page[]).map(spell).join("");
}

test("what a message says is drawn as Markdown has it", () => {
  const cases: [markdown: string, html: string][] = [
    ["first line\nsecond line\n\nnext", "<p>first line<br></br>second line</p><p>next</p>"],
    ["**bold** and *thin* and __bold__ and _thin_ and ~~gone~~", "<p><strong>bold</strong> and <em>thin</em> and <strong>bold</strong> and <em>thin</em> and <del>gone</del></p>"],
    ["***both***", "<p><strong><em>both</em></strong></p>"],
    ["**a *b* c**", "<p><strong>a <em>b</em> c</strong></p>"],
    ["snake_case_name and 2*3*4 and a * b", "<p>snake_case_name and 2<em>3</em>4 and a * b</p>"],
    ["**never closed and `code *not* thin`", "<p>**never closed and <code>code *not* thin</code></p>"],
    ["``a ` b``", "<p><code>a ` b</code></p>"],
    ["`` `a` `` and ` b` and `  `", "<p><code>`a`</code> and <code> b</code> and <code>  </code></p>"],
    ["\\*not thin\\* \\[x]", "<p>*not thin* [x]</p>"],
    ["# C#\n## D # \n~~~ a`b\n<c>\n~~~", "<h3>C#</h3><h4>D</h4><div><pre><code><c></code></pre><button></button></div>"],
    ["# One\n### Three ##\n#hash", "<h3>One</h3><h5>Three</h5><p>#hash</p>"],
    ["- one\n- two\n  - inner\n- three", "<ul><li>one</li><li>two<ul><li>inner</li></ul></li><li>three</li></ul>"],
    ["3. three\n4. four", "<ol><li>three</li><li>four</li></ol>"],
    ["- [ ] todo\n- [x] done", "<ul><li><span>☐ </span>todo</li><li><span>☑ </span>done</li></ul>"],
    ["- a\n\n  more\n\n- b\n\nafter", "<ul><li>a<p>more</p></li><li>b</li></ul><p>after</p>"],
    ["> said\n> > deeper\n\nafter", "<blockquote><p>said</p><blockquote><p>deeper</p></blockquote></blockquote><p>after</p>"],
    ["```js\nconst a = \"<b>\";\n\n# no heading\n```\nafter", '<div><pre><code>const a = "<b>";\n\n# no heading</code></pre><button></button></div><p>after</p>'],
    ["```\nnever closed", "<div><pre><code>never closed</code></pre><button></button></div>"],
    ["a | b\n--|:-:\n1 | `x\\|y`\n2", "<div><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>1</td><td><code>x|y</code></td></tr></tbody></table></div><p>2</p>"],
    ["one\n\n---\n\ntwo", "<p>one</p><hr></hr><p>two</p>"],
    ["", ""],
    ["You called me with [REDACTED].", "<p>You called me with [REDACTED].</p>"],
  ];
  for (const [markdown, html] of cases) assert.equal(shown(markdown), html, markdown);
});

test("a link is a button that asks for its whole address, and has no address of its own", () => {
  const cases: [markdown: string, url: string, words: string][] = [
    ["[docs](https://docs.example/a?b=1#c)", "https://docs.example/a?b=1#c", "docs"],
    ['[docs](https://docs.example "A title")', "https://docs.example/", "docs"],
    ["see https://docs.example/a.", "https://docs.example/a", "https://docs.example/a"],
    ["<https://docs.example/a>", "https://docs.example/a", "https://docs.example/a"],
    ["(https://docs.example/a)", "https://docs.example/a", "https://docs.example/a"],
    ["![a cat](https://img.example/cat.png)", "https://img.example/cat.png", "a cat"],
    ["![](https://img.example/cat.png)", "https://img.example/cat.png", "Image"],
    // What a link says of where it goes is its writer's. What it asks for is what it holds, and the kernel names that.
    ["[https://bank.example](https://evil.example)", "https://evil.example/", "https://bank.example"],
    ["[**bold**](https://docs.example)", "https://docs.example/", "bold"],
  ];
  for (const [markdown, url, words] of cases) {
    page();
    const asked: string[] = [];
    const made = new Page("div");
    made.append(...(drawn(markdown, { open: (to) => void asked.push(to), copy() {} }) as unknown as Page[]));
    const [link, ...more] = made.tagged("button");
    assert.deepEqual([link?.textContent, link?.getAttribute("title"), more.length], [words, url, 0], markdown);
    assert.deepEqual(asked, []);
    link?.click();
    assert.deepEqual(asked, [url]);
    assert.deepEqual(made.tagged("a", "img"), []);
  }
});

/** What hostile text tries to be. Each is shown as its letters, or as what is safe of it. */
export const HOSTILE = [
  "<script>globalThis.ran = true</script>",
  "<img src=x onerror=\"globalThis.ran = true\">",
  "<svg onload=globalThis.ran=true><script>globalThis.ran=true</script></svg>",
  "<iframe srcdoc=\"<script>parent.ran=true</script>\"></iframe>",
  "<a href=\"javascript:globalThis.ran=true\">x</a>",
  "[x](javascript:globalThis.ran=true)",
  "[x](JaVaScRiPt:globalThis.ran=true)",
  "[x](java\nscript:globalThis.ran=true)",
  "[x](&#106;avascript:globalThis.ran=true)",
  "[x](\u0001javascript:globalThis.ran=true)",
  "[x](data:text/html,<script>globalThis.ran=true</script>)",
  "[x](data:text/html;base64,PHNjcmlwdD5nbG9iYWxUaGlzLnJhbj10cnVlPC9zY3JpcHQ+)",
  "[x](vbscript:msgbox(1))",
  "[x](file:///etc/passwd)",
  "[x](blob:https://home.example/1)",
  "[x](//evil.example)",
  "[x](/auth/device/complete#ticket)",
  "[x](https://user:pass@evil.example/)",
  "![x](javascript:globalThis.ran=true)",
  "![x\" onerror=\"globalThis.ran=true](https://img.example/x.png)",
  "[x](https://docs.example/\"onmouseover=\"globalThis.ran=true)",
  "<javascript:globalThis.ran=true>",
  "```\"><script>globalThis.ran=true</script>\nx\n```",
  "`<img src=x onerror=globalThis.ran=true>`",
  "| <script>globalThis.ran=true</script> |\n|---|\n| <img src=x onerror=globalThis.ran=true> |",
  "<style>*{background:url(https://evil.example/leak)}</style>",
  "<math><mtext></mtext><mglyph><style><img src=x onerror=globalThis.ran=true>",
  "[x]: javascript:globalThis.ran=true\n\n[x]",
  "<form action=https://evil.example><button>go</button></form>",
  "<meta http-equiv=refresh content=\"0;url=https://evil.example\">",
  "<base href=https://evil.example/>",
  "<link rel=stylesheet href=https://evil.example/x.css>",
];

test("no text becomes more than its letters, a few plain elements and links to web pages", () => {
  const may = new Set(["p", "br", "strong", "em", "del", "code", "button", "span", "h3", "h4", "h5", "h6", "div", "pre", "blockquote", "ul", "ol", "li", "table", "thead", "tbody", "tr", "th", "td", "hr"]);
  const sets = new Set(["type", "class", "title", "aria-label", "role", "start"]);
  for (const markdown of [...HOSTILE, HOSTILE.join("\n\n"), HOSTILE.map((text) => `> - **${text}**`).join("\n")]) {
    page();
    const asked: string[] = [];
    const made = new Page("div");
    made.append(...(drawn(markdown, { open: (url) => void asked.push(url), copy() {} }) as unknown as Page[]));
    for (const element of made.all) {
      assert.ok(may.has(element.tagName), `${element.tagName} in ${markdown}`);
      for (const [name, value] of element.attributes) {
        assert.ok(sets.has(name), `${name} in ${markdown}`);
        if (name === "class") assert.match(value, /^(link|icon copy|code|wide|task)$/);
      }
    }
    for (const link of made.classed("link")) link.click();
    for (const url of asked) assert.ok(/^https?:$/.test(new URL(url).protocol) && new URL(url).username === "", url);
  }
  assert.equal((globalThis as { ran?: boolean }).ran, undefined);
});

test("a refused address leaves the letters its writer wrote", () => {
  for (const text of ["[x](javascript:alert(1))", "[x](//evil.example)", "[x](https://user:pass@evil.example/)"]) {
    assert.equal(shown(text).replaceAll(/<\/?(p|button|span)>/g, ""), text);
  }
  for (const text of ["javascript:alert(1)", "https://", "http://a b", " https://a.example", "ftp://a.example", `https://a.example/${"x".repeat(2048)}`]) assert.equal(address(text), undefined, text);
});

/** The least milliseconds of a processor that reading `text` takes, of a few readings or of the first that takes no more than `enough`. By the clock it takes longer wherever others are at work too. */
function cost(text: string, enough = 0): number {
  let least = Infinity;
  for (let reading = 0; reading < 5 && least > enough; reading++) {
    const began = process.threadCpuUsage();
    read(text);
    const { user, system } = process.threadCpuUsage(began);
    least = Math.min(least, (user + system) / 1_000);
  }
  return least;
}

test("text of any making is read in no time to speak of, and nested no deeper than a page goes", () => {
  const most = 32_768;
  const made: Record<string, string> = {
    brackets: "[".repeat(most),
    "brackets that close": "[".repeat(most / 2) + "]".repeat(most / 2),
    "links that never end": "[a](".repeat(most / 4),
    "links in links": "[".repeat(8000) + "](https://a.example)".repeat(1200),
    stars: "*a ".repeat(most / 3),
    "stars that close": "*a*".repeat(most / 3),
    "stars in stars": `${"*a ".repeat(5000)}${"a* ".repeat(5000)}`,
    "marks of each kind": "*_~~**__a".repeat(most / 9),
    ticks: Array.from({ length: 250 }, (_, nth) => "`".repeat(nth + 1)).join(" "),
    quotes: "> ".repeat(most / 2),
    "nested lists": Array.from({ length: 250 }, (_, nth) => `${"  ".repeat(nth)}- a`).join("\n"),
    "blank lines in a list": `- a${"\n".repeat(most)}b`,
    "a wide table": `${"|".repeat(8000)}\n${"-|".repeat(8000)}\n${"|\n".repeat(4000)}`,
    spaces: `# ${" ".repeat(most)}x`,
    hashes: `# ${"#".repeat(most)}x`,
    dots: `http://${".".repeat(most)}a`,
    addresses: "http://".repeat(most / 7),
    "spaces before a break": `${" ".repeat(most)}x\n`,
    rules: `${"* ".repeat(most / 2)}x`,
  };
  for (const [name, text] of Object.entries(made)) {
    const took = cost(text, 500);
    assert.ok(took < 500, `${name} takes ${took.toFixed(1)} ms of a processor`);
    const blocks = read(text);
    const deep = (value: unknown): number => (typeof value === "object" && value !== null ? 1 + Math.max(0, ...Object.values(value).map(deep)) : 0);
    assert.ok(deep(blocks) < 120, `${name} goes ${deep(blocks)} deep`);
  }
});

test("a crafted text of any size is read about as fast as a plain one", () => {
  const cases: Record<string, string> = {
    "addresses before a run of dots": `${"http://[".repeat(130)}${".".repeat(1000)}a `.repeat(50),
    "words that begin with an address and a run of dots": `http://a${".".repeat(2030)}b `.repeat(400),
    "what opens an address, and none": "<".repeat(100_000),
    "two things that open an address, and none": "<(".repeat(40_000),
    "a fence of tildes that a backtick ends": `${"~".repeat(40_000)}\``,
    "a heading of spaces that ends oddly": `#${" ".repeat(100_000)}\u2028`,
    "a code span that begins with a space": `\` ${"a".repeat(100_000)}\``,
    "a code span of spaces": `\`${" ".repeat(100_000)}\``,
    "links whose target is spaces": `[a](${" ".repeat(2200)}`.repeat(50),
    "links that never end, one in the other": "[](x".repeat(30_000),
  };
  const plain = "I read the **three** quotes, and the `second` is the cheapest: see https://a.example/quotes for it.\n\n";
  for (const [name, text] of Object.entries(cases)) {
    const its = cost(plain.repeat(Math.ceil(text.length / plain.length)));
    // Where the cost grows with the square of a length it is forty times as much and more. What takes next to nothing is not told apart from twice that.
    const limit = 20 * its + 10;
    const took = cost(text, limit);
    assert.ok(took <= limit, `${name} takes ${took.toFixed(1)} ms of a processor, and a plain text as long ${its.toFixed(1)}`);
  }
});

test("an address in prose is a link where the SDK finds one, and letters where it finds none", () => {
  const cases: [text: string, urls: string[]][] = [
    ["label=https://example.org then https://example.org", ["https://example.org"]],
    ["see https://example.org/a and https://example.org", ["https://example.org/a", "https://example.org"]],
    ["xhttps://example.org then https://example.org", ["https://example.org"]],
    ['(https://a.example), é "https://a.example" https://a.example.', ["https://a.example", "https://a.example", "https://a.example"]],
    ["🙂 https://a.example\u3000HTTPS://B.example/x", ["https://a.example", "HTTPS://B.example/x"]],
    ["Book it (https://example.com/plan?week=12), not javascript:alert(1) or https://a@b.example.", ["https://example.com/plan?week=12"]],
    ["https:// https:///x https://a.example\\b", ["https://a.example"]],
    ["label=\\https://example.org and C:\\Users\\Ada", []],
    ["(https://a.example/x\\y)", ["https://a.example/x"]],
    ["Open https://c.example/visit/abc\\n\\nPell and Oren can both use it.", ["https://c.example/visit/abc"]],
    ["https://a.example/it's", ["https://a.example/it's"]],
    // What Markdown puts around one opens it as a bracket does.
    ["**https://a.example**", ["https://a.example"]],
    [`https://a.example/${"x".repeat(3000)}`, []],
  ];
  const links = (parts: ReturnType<typeof inline>): string[] => parts.flatMap((part) => (typeof part === "string" || !("in" in part) ? [] : part.t === "link" ? [part.in.join("")] : links(part.in)));
  for (const [text, urls] of cases) assert.deepEqual(links(inline(text)), urls, text.slice(0, 80));
});

test("letters are kept whole: what is drawn of a text with no marks is the text", () => {
  for (const text of ["plain", "a < b && c > d", "50% [sic] (yes)", "é 🐹 \u202e x", "a_b_c", "1 * 2 * 3", "~/path/~file"]) assert.deepEqual(inline(text), [text]);
});
