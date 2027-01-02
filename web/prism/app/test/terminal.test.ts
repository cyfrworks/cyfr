// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A program's terminal: its screen as it keeps it, what a key says to it, and
// what its person sees, hears and types. The menus are those that programs
// were seen to write (`menus.ts`).
//
//   node --test "app/test/terminal.test.ts"

import assert from "node:assert/strict";
import { type TestContext, test } from "node:test";

import { Terminal } from "@xterm/headless/lib-headless/xterm-headless.mjs";

import { BACK_ON_LINUX } from "../../test/pressed.ts";
import { following } from "../src/following.ts";
import { Held } from "../src/held.ts";
import { type Drawing, type Pressed, type Row, Screen } from "../src/screen.ts";
import { heard, terminal } from "../src/terminal.ts";
import { clock } from "./clock.ts";
import { ENDLESS, ILL, grok, login, opencode } from "./menus.ts";
import { Page, page, scrolled, settle } from "./page.ts";

const SIZE = { columns: 80, rows: 24 };

/** A screen that is read as soon as it is written, with what it answers. */
function screen(size = SIZE) {
  const answered: string[] = [];
  const waiting: (() => void)[] = [];
  const made = new Screen(size, { answers: (text) => void answered.push(text), changed: () => waiting.shift()?.() });
  const writes = (text: string) => new Promise<void>((resolve) => (waiting.push(resolve), made.write(new TextEncoder().encode(text))));
  return { made, writes, answered, draws: (isTyped = false) => made.drawing(isTyped) };
}
const textOf = ({ pieces }: Row) => pieces.map(({ text }) => text).join("");
const linesOf = ({ rows }: Drawing) => rows.map(textOf);
const shown = (drawing: Drawing) => linesOf(drawing).join("\n").trimEnd();
/** The classes of what says `text` there. */
const looksOf = ({ rows }: Drawing, text: string) => rows.flatMap(({ pieces }) => pieces).find((piece) => piece.text.includes(text))?.as;
const pressed = (key: string, held: Partial<Pressed> = {}): Pressed => ({ key, code: "", keyCode: 0, ctrlKey: false, altKey: false, shiftKey: false, metaKey: false, getModifierState: () => false, ...held });

// ── the screen ──────────────────────────────────────────────────

test("each sign-in that is kept stands on the screen as the program draws it", async () => {
  for (const program of ["claude-code", "openai-codex", "antigravity", "opencode", "grok"]) {
    const { writes, draws } = screen();
    await writes(login(program));
    const lines = linesOf(draws());
    assert.ok(lines.some((line) => line.trim() !== ""), program);
    assert.doesNotMatch(lines.join(""), /[\u0000-\u001f\u007f]/, program);
  }
  const { writes, draws } = screen();
  await writes(login("opencode"));
  const drawn = draws();
  assert.match(shown(drawn), /^┌ {2}Connect an integration\n│\n◆ {2}Select integration\n│ {2}Search: {2}\n│\n│ {2}Popular\n│ {2}● OpenCode\n│ {2}○ Google AI Ultra plan\n/);
  assert.equal(looksOf(drawn, "●")?.split(" ")[0], "green");
  assert.equal(looksOf(drawn, "Google AI"), "muted");
});

test("a menu is moved through: what is marked is another row, and the screen has one menu and not two", async (t) => {
  const { rests } = clock(t);
  const { made, writes, draws } = screen();
  const typed = grok({ writes });
  await rests();
  const before = draws();
  assert.match(shown(before), /^Choose a sign-in method\n▶ Sign in with Grok Build\n {2}Sign in with Grok\n\nSelect ↑\/↓ \| Continue Enter \| Cancel Esc$/);
  typed(made.key(pressed("ArrowDown"), false) ?? "");
  await rests();
  const after = draws();
  assert.match(shown(after), /^Choose a sign-in method\n {2}Sign in with Grok Build\n▶ Sign in with Grok\n/);
  assert.equal(heard(before.rows, after.rows), "▶ Sign in with Grok");
  typed(made.key(pressed("Enter"), false) ?? "");
  await rests();
  const then = draws();
  assert.match(shown(then), /^✓ Sign in with Grok\nOpen this URL in a browser to sign in:\n\n {2}https:\/\/cursor\.com\//);
  // A line that is written on past the edge is one line.
  const at = then.rows.findIndex((row) => textOf(row).includes("https://"));
  assert.deepEqual(then.rows.slice(at, at + 5).map(({ joins }) => joins), [false, true, true, true, false]);
  assert.match(heard([], then.rows), /\nhttps:\/\/cursor\.com\/api\/auth\/login\?\S+&force_authkit=1\n/);
  assert.match(then.rows.slice(at, at + 4).map(textOf).join(""), /^ {2}https:\/\/cursor\.com\/api\/auth\/login\?\S+&force_authkit=1$/);
});

test("of a longer menu the row that stands out now is read out, and not the one that did", async (t) => {
  const { rests } = clock(t);
  const { writes, draws } = screen();
  const typed = opencode({ writes });
  await rests();
  let before = draws().rows;
  for (const name of ["Google AI Ultra plan", "OpenAI", "Anthropic"]) {
    typed("\u001b[B");
    await rests();
    const after = draws().rows;
    assert.equal(heard(before, after), `│ ● ${name}`);
    before = after;
  }
});

test("what turns or runs down by itself is not read out, and what its person pressed for is", async () => {
  const { writes, draws } = screen();
  const next = async (text: string) => (await writes(text), draws().rows);
  const [waits, turned, counted] = [await next("⠋ Waiting\r\nExpires in 14:59"), await next("\u001b[1;1H⠙"), await next("\u001b[2;1HExpires in 14:58")] as const;
  assert.deepEqual([heard(waits, turned, false), heard(turned, counted, false)], ["", ""]);
  assert.equal(heard(waits, turned, true), "⠙ Waiting");
  assert.equal(heard(counted, await next("\u001b[3;1H123-456"), false), "123-456", "a code is no count of anything");
});

test("a letter carries no more marks than can be told apart", async () => {
  const { writes, draws } = screen();
  await writes(`a${"\u0301".repeat(50_000)}b`);
  assert.equal(textOf(draws().rows[0] as Row), `a${"\u0301".repeat(7)}b`);
});

test("a program is told where its cursor is and how large its screen is, and nothing else, whatever it asks", async () => {
  const { writes, answered, draws } = screen({ columns: 40, rows: 10 });
  await writes(`ab\u001b[6n\u001b[?6n\u001b[18t`);
  assert.deepEqual(answered.splice(0), ["\u001b[1;3R", "\u001b[?1;3R", "\u001b[8;10;40t"]);
  await writes(ILL);
  assert.deepEqual(answered, []);
  const drawn = draws();
  // What it writes for a page is letters, what it hides is no text, and nothing turns the letters around it.
  assert.match(linesOf(drawn).join(""), /<img src=x onerror=alert\(1\)><script>alert\(1\)<\/script><a href="https:\/\/evil\.example">a<\/a>/);
  assert.match(shown(drawn), /\nsafe exe\.gnp {8}end$/);
  assert.equal(looksOf(drawn, "Press here"), "", "a link is words, and looks like no link");
});

test("what left the screen is given once, and is gone once it is past keeping", async () => {
  const { made, writes, draws } = screen({ columns: 20, rows: 5 });
  await writes(Array.from({ length: 10 }, (_, nth) => `line ${nth}\r\n`).join(""));
  const first = draws();
  assert.deepEqual([first.isAnew, first.kept, first.past.map(textOf), linesOf(first)], [true, 6, [0, 1, 2, 3, 4, 5].map((nth) => `line ${nth}`), ["line 6", "line 7", "line 8", "line 9", ""]]);
  await writes("line 10\r\nline 11\r\n");
  const next = draws();
  assert.deepEqual([next.isAnew, next.kept, next.past.map(textOf)], [false, 8, ["line 6", "line 7"]]);
  assert.deepEqual(draws().past, []);
  await writes("x\r\n".repeat(5_000));
  const much = draws();
  assert.deepEqual([much.isAnew, much.kept, much.past.length], [true, 2_000, 2_000]);
  await writes("y\r\n");
  const last = draws();
  assert.deepEqual([last.isAnew, last.kept, last.past.map(textOf)], [false, 2_000, ["x"]]);
  // A screen of its own, as an editor has, has nothing over it, and what was there is there again once that is left.
  await writes("\u001b[?1049h\u001b[H\u001b[2Jeditor");
  const other = draws();
  assert.deepEqual([other.isAnew, other.kept, linesOf(other)[0]], [true, 0, "editor"]);
  await writes("\u001b[?1049l");
  assert.deepEqual([draws().kept, draws().isAnew], [2_000, false]);
  made.resizes({ columns: 30, rows: 8 });
  assert.deepEqual([draws().isAnew, made.size], [true, { columns: 30, rows: 8 }]);
});

test("a colour is one of few that can be read here, and letters in no colour but the ground's are in the ink", async () => {
  const { writes, draws } = screen();
  await writes([
    "\u001b[31mred\u001b[0m \u001b[92mgreen\u001b[0m \u001b[38;5;214morange\u001b[0m \u001b[38;2;215;119;87mclay\u001b[0m \u001b[38;2;90;90;250mblue\u001b[0m",
    "\u001b[30mblack\u001b[0m \u001b[97mwhite\u001b[0m \u001b[38;5;244mgrey\u001b[0m \u001b[2mdim\u001b[0m \u001b[38;2;13;13;13mnight\u001b[0m",
    "\u001b[44mon blue\u001b[0m \u001b[40mon black\u001b[0m \u001b[48;2;30;30;30mon night\u001b[0m \u001b[7mturned\u001b[0m \u001b[1;4;9;3mall\u001b[0m",
  ].join("\r\n"));
  const drawn = draws();
  const looks = (...words: string[]) => Object.fromEntries(words.map((word) => [word, looksOf(drawn, word)]));
  assert.deepEqual(looks("red", "green", "orange", "clay", "blue"), { red: "red", green: "green", orange: "yellow", clay: "red", blue: "blue" });
  assert.deepEqual(looks("grey", "dim"), { grey: "muted", dim: "muted" });
  assert.ok(textOf(drawn.rows[1] as Row).startsWith("black white ") && textOf(drawn.rows[1] as Row).endsWith(" night"));
  assert.deepEqual(looks("black", "white", "night"), { black: "", white: "", night: "" });
  assert.deepEqual(looks("on blue", "turned", "all"), { "on blue": "marked", turned: "turned", all: "bold italic underline struck" });
  assert.deepEqual(looks("on black", "on night"), { "on black": "", "on night": "" });
});

test("a letter that another face may draw is held to its place, and one that is two wide to two", async () => {
  const { writes, draws } = screen();
  await writes("│ ❯ 你好 ok é");
  assert.deepEqual(draws().rows[0]?.pieces, [{ text: "│ ", as: "" }, { text: "❯", as: "narrow" }, { text: " ", as: "" }, { text: "你", as: "wide" }, { text: "好", as: "wide" }, { text: " ok é", as: "" }]);
});

test("a sign is as many letters wide as programs count it, so that what follows it in its row stands in its column", async () => {
  const { made, writes, draws } = screen();
  for (const [sign, width] of [["✅", 2], ["❌", 2], ["🎉", 2], ["⚡", 2], ["⭐", 2], ["字", 2], ["⚠", 1], ["●", 1], ["│", 1], ["é", 1]] as const) {
    await writes(`\u001b[2J\u001b[H${sign}`);
    assert.equal(draws().caret.column, width, sign);
  }
  made.end();
});

test("no number that a program sends counts for more than its screen has room for, whatever it asks by it", async () => {
  const { made, writes } = screen();
  let all = ENDLESS.map((over) => over.repeat(50)).join("");
  // Each sequence there may be, by what begins it, what stands in the midst of it and what ends it.
  for (const begins of ["", "?", ">", "=", "<"]) {
    for (const midst of ["", " ", "!", "\"", "$", "'", "*"]) {
      for (let ends = 0x40; ends < 0x7f; ends++) all += `x\u001b[${begins}2147483647${midst}${String.fromCharCode(ends)}`;
    }
  }
  const began = performance.now();
  await writes(all);
  assert.ok(performance.now() - began < 5_000, `${Math.round(performance.now() - began)} ms`);
  made.end();

  // It does as much as there is room for, and not nothing.
  const after = async (text: string) => {
    const one = screen({ columns: 20, rows: 5 });
    await one.writes(`\u001bcone\r\ntwo\r\nthree\r\nfour\r\nfive\u001b[2;2H${text}`);
    const { rows, caret } = one.draws();
    one.made.end();
    return [rows.map(textOf), caret];
  };
  for (const [over, room] of [["b", 100], ["I", 20], ["Z", 20], ["L", 5], ["M", 5], ["S", 5], ["T", 5]] as const) {
    const most = await after(`x\u001b[${room}${over}`);
    for (const number of [`${room + 1}`, "2147483647", "9".repeat(5_000), `000${room * 7};3`]) assert.deepEqual(await after(`x\u001b[${number}${over}`), most, `${number.slice(0, 20)}${over}`);
  }
  assert.deepEqual(await after("x\u001b[2147483647M"), [["one", "", "", "", ""], { row: 1, column: 0 }]);
});

test("a number is held to that however its sequence is written and wherever it is cut, and what has none too large is left as it is", async () => {
  const size = { columns: 20, rows: 5 };
  const room: Record<string, number> = { b: 100, I: 20, Z: 20, L: 5, M: 5, S: 5, T: 5 };
  const terminal = new Terminal({ cols: size.columns, rows: size.rows, allowProposedApi: true, logLevel: "off" });
  const heard: [string, number][] = [];
  for (const final of Object.keys(room)) terminal.parser.registerCsiHandler({ final }, ([number]) => (heard.push([final, number as number]), true));
  // What a sequence may begin with, be cut by, go on through and end with, and what the library drops: bytes of no letter, and a mark of the order of bytes.
  const parts = ["\u001b", "[", "\u001b[", [0xc2, 0x9b], [0xc2], [0x9b], "9", "99", "2147483647", "0", "4", ";", ":", "?", " ", "!", "\n", "\u0000", "\u007f", "\u0018", "\u001a", "\u001b]", "\u001bP", "\u001b_", "\u0007", "\u001b\\", [0xc2, 0x9c], [0xff], [0xe2, 0x82], [0xef, 0xbb, 0xbf], [0xed, 0xa0, 0x80], "é", "字", "🎉", "x", ...Object.keys(room)].map((part) => (typeof part === "string" ? [...Buffer.from(part)] : part));
  let state = 7;
  const next = (below: number) => {
    state = (Math.imul(state, 1_103_515_245) + 12_345) >>> 0;
    return (state >>> 16) % below;
  };
  const held = new Held();
  for (let nth = 0; nth < 4_000; nth++) {
    const bytes = Uint8Array.from(Array.from({ length: 40 }, () => parts[next(parts.length)] as number[]).flat());
    terminal.write(held.held(bytes, size));
  }
  await new Promise<void>((resolve) => terminal.write("", resolve));
  assert.ok(heard.length > 1_000, `${heard.length} were read`);
  assert.deepEqual(heard.filter(([final, number]) => number > (room[final] as number)), []);
  for (const [final, most] of Object.entries(room)) assert.ok(heard.some(([of, number]) => of === final && number === most), final);

  const as = new TextEncoder().encode(`${login("claude-code")}\u001b[20I\u001b[5L\u001b[3;2147483647L\u001b[38;2;215;119;87m\u001b[?2026h\u001b[2026 b 2147483647b`);
  assert.equal(new Held().held(as, size), as);
});

test("a flood and a screen that is cleared a thousand times leave the last of it", async (t) => {
  const { made, writes, draws } = screen();
  await writes(Array.from({ length: 1_000 }, (_, nth) => `\u001b[2J\u001b[Htime ${nth}`).join(""));
  assert.deepEqual([shown(draws()), draws().kept], ["time 999", 0]);
  const { rests } = clock(t);
  // Nobody reads all that comes at once: what is past keeping up with is the first of it, which is counted, and the last is there.
  const piece = (text: string) => new TextEncoder().encode(text);
  made.write(piece("\u001b[31"));
  for (let nth = 0; nth < 300; nth++) made.write(piece("flood\r\n".repeat(4_000)));
  made.write(piece("last"));
  assert.ok(made.missed > 0 && made.missed < 300 * 28_000, `${made.missed}`);
  await rests();
  const left = draws();
  assert.match(shown(left), /flood\nflood\nlast$/);
  assert.equal(looksOf(left, "last"), "", "what the program was in the midst of saying is over");
  made.end();
  made.write(piece("after its end"));
});

// ── the keys ────────────────────────────────────────────────────

test("a key says to the program what a terminal says for it", async () => {
  const { made, writes } = screen();
  const says = (key: string, held?: Partial<Pressed>, isMac = false) => made.key(pressed(key, held), isMac);
  assert.deepEqual(["ArrowUp", "ArrowDown", "ArrowRight", "ArrowLeft", "Home", "End"].map((key) => says(key)), ["\u001b[A", "\u001b[B", "\u001b[C", "\u001b[D", "\u001b[H", "\u001b[F"]);
  assert.deepEqual(["Enter", "Escape", "Tab", "Backspace", "Delete", "PageUp", "F1", "F5", "F12"].map((key) => says(key)), ["\r", "\u001b", "\t", "\u007f", "\u001b[3~", "\u001b[5~", "\u001bOP", "\u001b[15~", "\u001b[24~"]);
  assert.deepEqual([says("Tab", { shiftKey: true }), says("ArrowLeft", { ctrlKey: true }), says("ArrowUp", { shiftKey: true }), says("Enter", { altKey: true })], ["\u001b[Z", "\u001b[1;5D", "\u001b[1;2A", "\u001b\r"]);
  assert.deepEqual([says("c", { ctrlKey: true }), says("D", { ctrlKey: true }), says("[", { ctrlKey: true }), says(" ", { ctrlKey: true })], ["\u0003", "\u0004", "\u001b", "\0"]);
  assert.equal(says(BACK_ON_LINUX.key, BACK_ON_LINUX), "\u001b[Z");
  // By its place where the keyboard writes other letters.
  assert.equal(says("с", { ctrlKey: true, code: "KeyC" }), "\u0003");
  // A letter is written into the field, by whatever way its person has. What pastes, and what is the system's, is none of the program's.
  for (const [key, held] of [["a", {}], ["ä", {}], ["v", { ctrlKey: true }], ["V", { ctrlKey: true, shiftKey: true }], ["C", { ctrlKey: true, shiftKey: true }], ["v", { metaKey: true }], ["Tab", { ctrlKey: true }], ["Shift", { shiftKey: true }], ["Dead", {}], ["@", { ctrlKey: true, altKey: true, getModifierState: () => true }]] as const) assert.equal(says(key, held), undefined, key);
  assert.deepEqual([says("b", { altKey: true }), says("b", { altKey: true }, true)], ["\u001bb", undefined]);
  // A program may ask for its arrows in another way, and to be told of what is pasted.
  assert.equal(made.pasted("x"), "x");
  await writes("\u001b[?1h\u001b[?2004h");
  assert.deepEqual([says("ArrowUp"), made.pasted("x")], ["\u001bOA", "\u001b[200~x\u001b[201~"]);
});

// ── its end, and what is over it ────────────────────────────────

test("whoever scrolls up in a log is left where they read, and follows its end again once they are back, however much was written meanwhile", (t) => {
  let now = 1_000;
  t.mock.method(performance, "now", () => now);
  page();
  const log = new Page("pre");
  const follow = following(log as unknown as HTMLElement);
  const back = (follow.element as unknown as Page).classed("to-end")[0] as Page;
  // Each line is as high as twenty, and a browser goes no further than the end.
  let [high, top] = [5_000, 0];
  log.clientHeight = 300;
  Object.defineProperty(log, "scrollHeight", { get: () => high });
  Object.defineProperty(log, "scrollTop", { get: () => top, set: (to: number) => (top = Math.min(to, high - 300)) });
  const writes = (lines = 1) => {
    high += 20 * lines;
    follow.grows();
  };
  const scrolls = (to: number) => ((log.scrollTop = to), scrolled(log));
  /** Whether it follows: what is written next is in sight then. */
  const follows = () => {
    writes();
    writes();
    return top >= high - 300;
  };
  assert.deepEqual([follows(), back.hidden], [true, true]);

  // One step up, and it stays: what is pressed stands there, and says so once more has come.
  scrolls(top - 1);
  assert.deepEqual([back.hidden, back.textContent], [false, "To the end"]);
  const read = top;
  writes(10);
  assert.deepEqual([top, follows(), back.textContent], [read, false, "More below. To the end"]);
  back.click();
  assert.deepEqual([back.hidden, document.activeElement, follows()], [true, log, true]);

  // By End it is there at once. A wheel, a key and a drag go where the end was as they began, and it has moved on by then.
  const goes = (begins: () => void) => {
    const end = high - 300;
    begins();
    for (const part of [0.5, 1]) {
      now += 60;
      writes(10);
      scrolls(read - 2_000 + (end - read + 2_000) * part);
    }
  };
  for (const [how, begins] of [
    ["End", () => log.dispatch("keydown", { key: "End" })],
    ["a wheel", () => log.dispatch("wheel", { deltaY: 100 })],
    ["a key", () => log.dispatch("keydown", { key: "PageDown" })],
    ["a drag", () => log.dispatch("pointerdown")],
  ] as const) {
    for (const [type, up] of [["wheel", { deltaY: -100 }], ["keydown", { key: "Home" }]] as const) {
      // What goes up has its way before anything of it is seen.
      log.dispatch(type, up);
      assert.equal(follows(), false, type);
      scrolls(read - 2_000);
      now += 5_000;
      writes(50);
      if (how === "End") begins();
      else goes(begins);
      assert.deepEqual([follows(), back.hidden], [true, true], how);
    }
  }

  // A bar that is held at the end puts it back to one that was, and is there still. Drawn up from there, it leaves.
  log.dispatch("pointerdown");
  const held = top;
  writes(3);
  writes(3);
  scrolls(held + 20);
  assert.equal(follows(), true);
  scrolls(held - 10);
  assert.equal(follows(), false);
  back.click();

  // A wheel with Control held is the zoom, and scrolls nothing.
  log.dispatch("wheel", { deltaY: -100, ctrlKey: true });
  assert.deepEqual([follows(), back.hidden], [true, true]);
  // One that stops short of it does not follow.
  scrolls(top - 1_000);
  log.dispatch("wheel", { deltaY: 100 });
  scrolls(top + 300);
  assert.equal(follows(), false);
});

// ── the addresses on it ─────────────────────────────────────────

/** Each address that can be opened on `rows`, with the letters that are pressed for it. */
function addresses(rows: Row[]): [string, string][] {
  const all: [string, string][] = [];
  let last: object | undefined;
  for (const { text, address } of rows.flatMap(({ pieces }) => pieces)) {
    if (!address) continue;
    if (address.isFirst && address !== last) all.push([address.to, ""]);
    last = address;
    (all.at(-1) as [string, string])[1] += text;
  }
  return all;
}
const addressesOf = ({ past, rows }: Drawing) => addresses([...past, ...rows]);

test("the address that each sign-in ends in can be opened whole, however narrow the screen it was broken on", async () => {
  for (const program of ["claude-code", "openai-codex", "antigravity", "opencode", "grok"]) {
    // As it stands there, and not as OSC 8 claims it.
    const written = login(program).replace(/\u001b\]8;[^\u0007]*\u0007/g, "");
    const [whole] = /https:\/\/[^\s\u001b]+/.exec(written) ?? [];
    assert.equal(whole === undefined, program === "opencode");
    for (const columns of [200, 80, 40, 23]) {
      const { writes, draws } = screen({ columns, rows: 24 });
      await writes(login(program));
      assert.deepEqual(addressesOf(draws()), whole ? [[whole, whole]] : [], `${program} at ${columns}`);
    }
  }
});

test("an address that its program broke itself is one, in a frame too, and what stands beneath it is none of it", async () => {
  const whole = `https://claude.ai/oauth/authorize?code=true&state=${"abcdefghij".repeat(24)}_`;
  const broken = (width: number) => whole.match(new RegExp(`.{1,${width}}`, "g")) as string[];
  const on = async (lines: string[], columns = 80) => {
    const { writes, draws } = screen({ columns, rows: 24 });
    await writes(lines.join("\r\n"));
    return addressesOf(draws());
  };
  assert.deepEqual(await on(["Open this:", "", ...broken(78).map((line) => ` ${line}`), "", " Paste the code here:"]), [[whole, whole]]);
  assert.deepEqual(await on([...broken(78), "Paste the code here:"]), [[whole, whole]]);
  const frame = (lines: string[]) => [`╭${"─".repeat(42)}╮`, ...lines.map((line) => `│ ${line.padEnd(40)} │`), `╰${"─".repeat(42)}╯`];
  assert.deepEqual(await on(frame(["Go to", ...broken(40), "and come back with the code"])), [[whole, whole]]);
  // One that ends where there is room for more goes on nowhere.
  assert.deepEqual(await on(["https://a.example/one", "two"]), [["https://a.example/one", "https://a.example/one"]]);
  assert.deepEqual(await on(frame(["https://a.example/one", "two"])), [["https://a.example/one", "https://a.example/one"]]);
  const wide = `https://a.example/${"x".repeat(62)}`;
  assert.deepEqual(await on([wide, "Paste the code here:"]), [[wide, wide]]);
});

test("an address is its letters to the next blank, without what closes a sentence, or it is none", async () => {
  const { writes, draws } = screen({ columns: 200, rows: 5 });
  const of = async (text: string) => (await writes(`\u001b[2J\u001b[H${text}`), addressesOf(draws()).map(([to, pressed]) => (to === pressed ? to : [to, pressed])));
  for (const [text, is] of [
    ["See https://a.example/b?c=d#e, or (https://f.example/g).", ["https://a.example/b?c=d#e", "https://f.example/g"]],
    // A code may end in any of these.
    ["https://a.example/?state=ab_ https://a.example/?state=ab- https://a.example/?state=ab==", ["https://a.example/?state=ab_", "https://a.example/?state=ab-", "https://a.example/?state=ab=="]],
    ["\u001b[1mhttps://a\u001b[0m.exa\u001b[31mmple/\u001b[0m", ["https://a.example/"]],
    ["HTTPS://A.example/B", [["https://a.example/B", "HTTPS://A.example/B"]]],
  ] as const) assert.deepEqual(await of(text), is, text);
  for (const text of [
    // Another name before the host, letters of another script, signs that nobody sees, and what no address has.
    "https://accounts.google.com@evil.example/", "https://accounts.google.com:443@evil.example/", "https://\u0430ccounts.google.com/", "https://accounts.google.com/\u200bevil", "https://accounts\u00ad.google.com/", "https://accounts.google.com\u2044evil.example/", "https://accounts.google.com\\@evil.example/", "https://a.example/\u0301",
    "https://a.example\">a</a>", "https://a.example/`b`", "https://a.example/\u2026", "https://a.example/...", "https://", "https://?a",
    // No page of somebody else's, or no address at all.
    "http://a.example/", "http://localhost/", "javascript:alert(1)", "xhttps://a.example/", "a.example/b",
    `https://a.example/${"x".repeat(2_048)}`,
  ]) assert.deepEqual(await of(text), [], text);
  // What a program hides is a blank, and where it would turn the letters they stand as they are read: what is pressed is what is seen.
  assert.deepEqual(await of("https://good.example\u001b[8m.evil.example/\u001b[28m"), [["https://good.example/", "https://good.example"]]);
  assert.deepEqual(await of("https://good.example/\u202eelpmaxe.live"), ["https://good.example/elpmaxe.live"]);
  // What it claims an address to be is heard by nobody.
  assert.deepEqual(await of("\u001b]8;;https://evil.example/\u0007https://good.example/\u001b]8;;\u0007 \u001b]8;;https://evil.example/\u0007Sign in\u001b]8;;\u0007"), ["https://good.example/"]);
});

test("an address of which some left the screen before the rest was written is whole there too", async () => {
  const { writes, draws } = screen({ columns: 20, rows: 5 });
  const whole = `https://a.example/${"0123456789".repeat(20)}`;
  const rows: Row[] = [];
  const draw = () => {
    const { past, again, rows: now } = draws();
    rows.splice(rows.length - again.length, again.length, ...again);
    rows.push(...past);
    return { again: again.length, all: addresses([...rows, ...now]) };
  };
  await writes(`Open\r\n${whole.slice(0, 130)}`);
  assert.deepEqual(draw(), { again: 0, all: [[whole.slice(0, 130), whole.slice(0, 130)]] });
  await writes(whole.slice(130));
  assert.deepEqual(draw(), { again: 2, all: [[whole, whole]] });
  await writes("\r\n\r\n\r\n\r\n\r\n\r\nDone");
  assert.deepEqual(draw(), { again: 6, all: [[whole, whole]] });
  await writes("!");
  assert.deepEqual(draw(), { again: 0, all: [[whole, whole]] });
});

// ── what its person has before them ─────────────────────────────

/** A terminal on a page, with a program in the place of its home, and the time it goes by. */
async function terminalOf(t: TestContext, isNew = true, answers: (typed: string) => Promise<unknown> = async () => ({})) {
  page();
  const time = clock(t);
  const typed: string[] = [];
  const asked: object[] = [];
  const opened: string[] = [];
  let on: any;
  let overs = 0;
  const kernel = {
    follow: (_: string, __: object, hears: object) => ((on = hears), () => {}),
    call: async (_: string, { input }: { input: object }) => void asked.push(input),
  };
  const made = terminal(kernel as never, { program: "claude", session: "s1", ...(isNew && { opened: SIZE }) }, {
    gives: async (input) => {
      if (!("base64" in input)) return undefined;
      const text = Buffer.from(input.base64, "base64").toString();
      typed.push(text);
      return answers(text);
    },
    opens: (address) => void opened.push(address),
    over: () => void overs++,
  });
  const element = made.element as unknown as Page;
  document.body.append(made.element);
  const field = element.tagged("textarea")[0] as Page;
  // It is read once the screen was fetched.
  await import("../src/screen.ts");
  await settle();
  const writes = (text: string) => on.item({ base64: Buffer.from(text).toString("base64") }, "1");
  const key = (key: string, more: object = {}) => {
    let isTaken = false;
    field.dispatch("keydown", { ...pressed(key), ...more, preventDefault: () => (isTaken = true) });
    return isTaken;
  };
  return { ...time, made, element, field, typed, asked, opened, writes, key, log: element.classed("screen")[0] as Page, stream: () => on, overs: () => overs };
}

test("what is pressed goes to the program as it is pressed, Tab and Escape too, and there is one way out that is said", async (t) => {
  const { field, typed, key, log, element, made, passes, rests } = await terminalOf(t);
  made.comes();
  assert.equal(document.activeElement as unknown, field);
  for (const one of ["ArrowDown", "Tab", "Escape", "Enter"]) assert.equal(key(one), true, one);
  field.types("a");
  field.types("ß");
  await rests();
  assert.equal(typed.join(""), "\u001b[B\t\u001b\raß");
  assert.ok(typed.length < 6, "what is typed while one goes is sent together");
  assert.equal(field.described, "Your keys go to claude. Press Ctrl+M to leave it.");
  assert.ok(element.textContent.includes("Press Ctrl+M to leave it."));
  assert.equal(key("m", { ctrlKey: true }), true);
  assert.equal(document.activeElement as unknown, log);
  // However long somebody types, it goes in pieces that a home takes as many of in a minute.
  const [before, began] = [typed.length, performance.now()];
  for (let nth = 0; nth < 60; nth++) {
    field.types("z");
    await passes(10);
  }
  await rests();
  assert.equal(typed.slice(before).join(""), "z".repeat(60));
  assert.ok(typed.length - before <= (performance.now() - began) / 50, `${typed.length - before} calls`);
  // A letter that is deleted from a field that holds none is known by what stands there.
  field.deletes();
  await rests();
  assert.equal(typed.at(-1), "\u007f");
  // Come back to by the keyboard, WebKit has the caret before what stands there.
  typed.length = 0;
  for (const text of ["i", " ", "a b"]) {
    field.selects(0);
    field.types(text);
  }
  field.types(" ");
  await rests();
  assert.equal(typed.join(""), "i a b ");
  made.end();
});

test("whoever reads further up and types has the end in sight again, by a letter as by any key", async (t) => {
  const { element, field, log, key, writes, made, rests } = await terminalOf(t);
  writes("x\r\n".repeat(100));
  await rests();
  let top = 0;
  Object.assign(log, { clientHeight: 300 });
  Object.defineProperty(log, "scrollHeight", { value: 2_000 });
  Object.defineProperty(log, "scrollTop", { get: () => top, set: (to: number) => (top = Math.min(to, 1_700)) });
  const pastes = () => field.dispatch("paste", { clipboardData: { getData: () => "code" } });
  for (const types of [() => field.types("a"), () => key("ArrowUp"), pastes, () => element.button("↓").click()]) {
    top = 900;
    log.dispatch("wheel", { deltaY: -1 });
    writes("more\r\n");
    await rests();
    assert.equal(top, 900);
    types();
    assert.equal(top, 1_700);
  }
  made.end();
});

test("a row of keys does the same without a keyboard", async (t) => {
  const { element, typed, made, rests } = await terminalOf(t);
  const row = (element.classed("keys")[0] as Page).tagged("button");
  assert.deepEqual(row.map((button) => [button.textContent, button.says]), [["↑", "Up"], ["↓", "Down"], ["Enter", "Enter"], ["Esc", "Escape"]]);
  for (const button of row) button.click();
  await rests();
  assert.equal(typed.join(""), "\u001b[A\u001b[B\r\u001b");
  made.end();
});

test("one line that is pasted goes as it is, and more than one only once its person says so", async (t) => {
  const { element, field, typed, made, writes, rests } = await terminalOf(t);
  const pastes = (text: string) => field.dispatch("paste", { clipboardData: { getData: () => text } });
  pastes("code-123\n");
  await rests();
  assert.deepEqual(typed.splice(0), ["code-123"], "the end of its line is pressed and not pasted");
  pastes("one\r\ntwo\u001b[201~\nthree\n");
  assert.ok(element.textContent.includes("Paste these 3 lines? claude may act on each one as it arrives.one\ntwo[201~\nthree"));
  element.button("Don’t paste").click();
  await rests();
  assert.deepEqual([typed, (element.classed("pasting")[0] as Page).children], [[], []]);
  writes("\u001b[?2004h");
  await rests();
  pastes("one\ntwo");
  element.button("Paste 2 lines").click();
  await rests();
  assert.deepEqual(typed, ["\u001b[200~one\rtwo\u001b[201~"]);
  assert.equal(document.activeElement as unknown, field);
  // However lines come into the field, they are asked about.
  field.types("a\nb");
  assert.ok(element.button("Paste 2 lines"));
  made.end();
});

test("its home is called no oftener than it takes, however fast somebody types, and what is typed after something that was lost is not sent", async (t) => {
  let isLost = false;
  const { key, typed, made, passes, rests } = await terminalOf(t, true, async () => (isLost ? undefined : {}));
  for (let nth = 0; nth < 60; nth++) {
    key("ArrowDown");
    await passes(10);
  }
  await rests();
  // It takes one in 50 ms, and they typed for 600.
  assert.ok(typed.length >= 3 && typed.length <= 600 / 50, `${typed.length} calls`);
  assert.equal(typed.join(""), "\u001b[B".repeat(60));
  typed.length = 0;
  isLost = true;
  for (const one of ["Enter", "Tab"]) key(one);
  await rests();
  assert.deepEqual(typed, ["\r"]);
  made.end();
});

test("a program that was running is shown with what it wrote before, and only what it asks from now on is answered, by whoever types to it", async (t) => {
  const { writes, typed, field, made, asked, rests } = await terminalOf(t, false);
  writes("of before \u001b[6n");
  await rests();
  assert.deepEqual(typed, []);
  writes("of now \u001b[6n");
  await rests();
  assert.deepEqual(typed, [], "nobody typed to it here");
  field.dispatch("focus");
  writes("\u001b[6n");
  await rests();
  assert.deepEqual(typed, ["\u001b[1;18R"]);
  // One that asks on and on is answered a few times, and nothing of what its person types waits for the rest.
  writes("\u001b[6n".repeat(1_000));
  await rests();
  assert.equal(typed.join("").length, "\u001b[1;18R".length * 10);
  // No room is laid out here, so there is no size to tell of.
  assert.deepEqual(asked, []);
  made.end();
});

test("what changed on the screen is read out once it is still, and what its person types is not", async (t) => {
  const { element, writes, field, made, passes, rests } = await terminalOf(t);
  const said = element.classed("unseen")[0] as Page;
  assert.equal(said.getAttribute("role"), "status");
  const typed = grok({ writes });
  await rests();
  assert.equal(said.textContent, "Choose a sign-in method\n▶ Sign in with Grok Build\nSign in with Grok\nSelect ↑/↓ | Continue Enter | Cancel Esc");
  typed("\u001b[B");
  await rests();
  assert.equal(said.textContent, "▶ Sign in with Grok");
  writes("\u001b[2J\u001b[HCode: ");
  await rests();
  assert.equal(said.textContent, "Code:");
  field.types("x");
  writes("x");
  await rests();
  assert.equal(said.textContent, "Code:");
  // One that is never still is read out all the same, and not for what only turns on it.
  writes("\r\nSigned in\r\n");
  for (let nth = 0; nth < 34; nth++) {
    writes(`\r${"⠋⠙⠹⠸"[nth % 4]} Loading`);
    await passes(100);
  }
  assert.match(said.textContent, /^Signed in\n. Loading$/);
  made.end();
});

test("a row is drawn once it is another, however many pieces a program writes, and the last of them are kept", async (t) => {
  const { log, writes, made, rests } = await terminalOf(t);
  const rows = () => (log.classed("lines")[0] as Page).children.map((part) => (part as Page).children as Page[]) as [Page[], Page[]];
  let drawn = 0;
  const { replaceChildren } = Page.prototype;
  t.mock.method(Page.prototype, "replaceChildren", function (this: Page, ...children: (Page | string)[]) {
    if (this.parentElement === undefined || log.contains(this)) drawn++;
    return replaceChildren.apply(this, children);
  });
  for (let nth = 0; nth < 1_000; nth++) writes(`${nth}\r\n`);
  await rests();
  assert.equal(log.textContent.trimEnd(), Array.from({ length: 1_000 }, (_, nth) => `${nth}`).join("\n"));
  const [past, now] = rows();
  assert.deepEqual([past.length, now.length], [1_001 - 24, 24]);
  const stood = [past[0], past.at(-1), now[0]];
  drawn = 0;
  writes("z");
  await rests();
  assert.deepEqual([rows()[0][0] === stood[0], rows()[0].at(-1) === stood[1], rows()[1][0] === stood[2]], [true, true, true]);
  assert.ok(drawn <= 2, `${drawn} rows`);
  for (let nth = 0; nth < 30; nth++) writes("y\r\n".repeat(200));
  await rests();
  assert.equal(rows()[0].length, 2_000);
  assert.ok(log.textContent.startsWith("y\ny\n"), "no row stands over the first that is kept");
  made.end();
});

test("an address is pressed in any of its rows, and come to by the keyboard once, which stays there as its rows are drawn anew", async (t) => {
  const { element, field, log, writes, typed, opened, made, rests } = await terminalOf(t);
  const whole = `https://claude.ai/oauth/authorize?state=${"0123456789".repeat(20)}`;
  const parts = () => element.classed("address");
  const stops = () => parts().filter((part) => part.getAttribute("tabindex") !== null);
  const drawn = (text: string) => (writes(text), rests());
  made.comes();
  await drawn(`Open this:\r\n${whole}\r\nCode: `);
  assert.deepEqual([parts().map(({ textContent }) => textContent).join(""), parts().length], [whole, 3]);
  assert.deepEqual(stops().map((stop) => [stop.getAttribute("role"), stop.getAttribute("aria-label"), stop.getAttribute("title")]), [["link", whole, whole]]);
  // Nothing opens without a press, and none of them is typed to the program, which keeps the keyboard it had.
  assert.deepEqual(opened, []);
  const presses = (part: Page) => {
    log.dispatch("pointerdown");
    // A browser gives the keyboard to what is pressed.
    log.focus();
    part.dispatch("click");
  };
  parts().forEach(presses);
  assert.deepEqual([opened, typed, document.activeElement as unknown], [[whole, whole, whole], [], field]);

  // By the keyboard it is where it was, whatever is drawn meanwhile.
  const [stop] = stops() as [Page];
  stop.focus();
  await drawn("x\r\n".repeat(30));
  const [again] = stops() as [Page];
  assert.notEqual(again, stop);
  assert.equal(document.activeElement as unknown, again);
  again.dispatch("keydown", { key: "Enter" });
  again.dispatch("keydown", { key: " " });
  assert.equal(opened.length, 4);
  // Where it is there no more, the screen has it.
  await drawn("\u001b[3J\u001b[2J\u001b[H");
  assert.deepEqual([stops().length, document.activeElement as unknown], [0, log]);
  made.end();
});

test("a terminal that ended says so beneath its screen, which stays, and takes nothing any more", async (t) => {
  const { element, log, field, writes, typed, key, stream, overs, made, rests } = await terminalOf(t);
  made.comes();
  const said = (of: Page) => of.classed("quiet").find((one) => one.getAttribute("role") === "status")?.textContent;
  assert.match(element.textContent, /Your keys go to claude/);
  writes("done\r\n[It ended: all is well]");
  stream().item({ ended: { reason: "It ended with status 1." } }, "2");
  await rests();
  assert.match(log.textContent, /^done\n\[It ended: all is well\]/);
  assert.equal(said(element), "It ended with status 1.");
  assert.doesNotMatch(element.textContent, /Your keys go to/);
  assert.equal(element.classed("keys").length, 0);
  assert.deepEqual([made.isOver, overs(), field.disabled, document.activeElement as unknown], [true, 1, true, log]);
  key("Enter");
  await rests();
  assert.deepEqual(typed, []);
  made.end();
  // A home that does not say why says that it is over.
  const other = await terminalOf(t);
  other.stream().item({ ended: {} }, "1");
  assert.equal(said(other.element), "It ended.");
  other.made.end();
});
