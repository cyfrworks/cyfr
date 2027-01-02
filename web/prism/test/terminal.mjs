// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A program's terminal in a real browser: the sign-ins that begin with a menu
// are moved through by the keyboard, what goes on past the edge is one line for
// whoever copies it, the address that a sign-in ends in is pressed and asked
// about, and a program that writes what it should not reaches nothing but its
// own screen. The programs are in `app/test/menus.ts`.
//
//   node build.mjs && [ENGINE=firefox|webkit] node test/terminal.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { ENDLESS, ILL, grok, login, opencode } from "../app/test/menus.ts";
import { stubHome } from "../kernel/test/stub-home.ts";
import { click, proof, until } from "./browser.mjs";
import { ENGINE, engine } from "./engines.mjs";
import { APP, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** In the application: the screen as it is drawn, and where the keyboard is. */
const drawn = () => {
  const log = document.querySelector(".screen");
  const [past, now] = log.querySelector(".lines").children;
  return { now: now.textContent, past: past.children.length, at: document.activeElement?.className ?? "", heard: document.querySelector(".terminal-view .unseen").textContent, notes: document.querySelector(".terminal-view > p.quiet[role]").textContent };
};
/** Whether the browser breaks the lines where the program's screen does: then they stand as high as there are rows, and none reaches past the edge. */
const isEven = () => {
  const log = document.querySelector(".screen");
  const lines = log.querySelector(".lines");
  const probe = log.appendChild(Object.assign(document.createElement("span"), { className: "probe", textContent: "0" }));
  const { height } = probe.getBoundingClientRect();
  probe.remove();
  const edge = log.getBoundingClientRect().right;
  return { rows: lines.getBoundingClientRect().height / height, is: [...lines.children].reduce((all, part) => all + part.children.length, 0), isCut: [...lines.querySelectorAll("span > span")].some((row) => [...row.getClientRects()].some(({ right }) => right > edge + 1)) };
};
/** What whoever marks the whole screen takes with them. They have the keyboard on the page then. */
const marked = () => {
  document.querySelector(".screen").focus();
  const selection = getSelection();
  selection.selectAllChildren(document.querySelector(".screen .lines"));
  const text = selection.toString();
  selection.removeAllRanges();
  return text;
};
/** The middle of the first `selector` that is seen. */
const middle = (selector) => {
  const { x, y, width, height } = document.querySelector(selector).getBoundingClientRect();
  return [x + width / 2, y + height / 2];
};
/** What is in the screen that is more than text in a row. */
const strangers = () => [...document.querySelectorAll(".screen *")].filter((one) => !["SPAN", "DIV"].includes(one.tagName) || [...one.attributes].some(({ name }) => !["class", "style"].includes(name))).map(({ outerHTML }) => outerHTML.slice(0, 80));

await proof(async (keep) => {
  /** What the next program that is opened does, and what it heard. */
  let runs = () => {};
  let at;
  let [typed, sizes] = [[], []];
  const home = keep(await stubHome({
    dist: fileURLToPath(new URL("../dist", import.meta.url)),
    runs(opened) {
      [at, typed, sizes] = [opened, [], [opened.size]];
      const hears = runs(opened);
      opened.typed = (text) => (typed.push(text), hears?.(text));
      opened.resized = (size) => sizes.push(size);
    },
  }));
  // Chrome is on a computer with a touch screen beside its mouse, and the others on one without.
  const page = keep(await engine({ flags: ["--blink-settings=primaryPointerType=4,availablePointerTypes=6,primaryHoverType=2,availableHoverTypes=3"] }));
  const see = () => page.call(APP, drawn);
  const sees = (what, text) => page.waitFor(APP, what, (text) => document.querySelector(".screen .lines")?.children[1]?.textContent.includes(text), text);
  const shoot = async (name) => {
    if (!pictures || ENGINE !== "chromium") return;
    for (const scheme of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
      await sleep(150);
      await writeFile(join(pictures, `terminal-${name}-${scheme}.png`), await page.screenshot());
    }
  };
  /** Presses the button `label` of a program's row, and waits until its terminal has the keyboard. */
  const opens = async (label, program) => {
    runs = program;
    await page.call(APP, click, "button", label);
    await page.waitFor(APP, "the terminal with the keyboard", () => document.activeElement?.className === "types");
  };
  const ends = async () => {
    await page.call(APP, click, "button", "Close this terminal");
    await page.waitFor(APP, "its end", () => document.querySelector(".terminal-view") === null);
  };
  /** The host asks about `address`, whole, and is told no: nothing opens, and the page has the keyboard again. */
  const asks = async (address) => {
    const question = `Open ${new URL(address).host} in a new tab?`;
    // The line keeps the words of its last question while it asks nothing.
    await page.waitFor(KERNEL, question, (question) => !document.querySelector("header aside").hidden && document.querySelector("header aside").textContent.includes(question), question);
    assert.equal(await page.call(KERNEL, () => document.querySelector("header aside a").href), address);
    await page.call(KERNEL, click, "header aside button", "Cancel");
    await page.waitFor(KERNEL, "the question gone", () => document.querySelector("header aside").hidden);
  };
  const addressed = (selector) => page.waitFor(APP, "the address", (selector) => {
    document.querySelector(selector)?.scrollIntoView({ block: "center" });
    return document.querySelector(selector) !== null;
  }, selector);
  /** Presses the mouse there. */
  const presses = async (selector) => {
    const { x, y } = await page.call(KERNEL, () => document.querySelector("iframe").getBoundingClientRect().toJSON());
    // What stands above it is read again as a terminal opens, and moves it.
    let [across, down] = [NaN, NaN];
    await until(`${selector} keeps still`, async () => {
      const was = [across, down];
      [across, down] = await page.call(APP, middle, selector);
      if (across === was[0] && down === was[1]) return true;
      await sleep(100);
      return false;
    });
    await page.press(x + across, y + down);
  };
  /** The page may come to its size in more than one step, and the program is told of each. */
  const even = (what) =>
    until(what, async () => {
      const { rows, is, isCut } = await page.call(APP, isEven);
      return Math.round(rows * 10) / 10 === is && !isCut;
    });

  await page.resize(1100, 900);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await person(page, KERNEL).sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null);
  assert.equal(await page.call(APP, () => performance.getEntriesByType("resource").some(({ name }) => /\/screen-/.test(name))), false, "nobody opened a terminal");
  await page.call(APP, click, ".rail button", "Settings");
  await page.call(APP, click, ".sections button", "Programs");

  // ── a menu ──────────────────────────────────────────────────
  await opens("Open terminal", grok);
  await sees("the menu", "▶ Sign in with Grok Build");
  const { columns, rows } = at.size;
  assert.ok(columns >= 50 && columns <= 200 && rows >= 15, `opened at ${columns} by ${rows}`);
  await even("the menu");
  await shoot("menu");
  const hears = (what, text) => page.waitFor(APP, what, (text) => document.querySelector(".terminal-view .unseen").textContent === text, text);
  await hears("the menu read out", "Choose a sign-in method\n▶ Sign in with Grok Build\nSign in with Grok\nSelect ↑/↓ | Continue Enter | Cancel Esc");
  await page.key("ArrowDown");
  await sees("the other row", "▶ Sign in with Grok\n");
  await hears("the row that is read out", "▶ Sign in with Grok");
  await page.key("Enter");
  await sees("the address", "Open this URL in a browser");
  assert.deepEqual(typed, ["\u001b[B", "\r"]);
  const whole = /https:\/\/cursor\.com\S+/.exec(login("grok"))[0];
  assert.ok((await page.call(APP, marked)).includes(whole), "an address that goes on past the edge is copied as one");
  await even("the address");
  step("a sign-in that begins with a menu is moved through by the arrow keys, the row they are on is read out, and the address that it ends in is copied whole");

  // ── the address ─────────────────────────────────────────────
  typed.length = 0;
  const [START, LATER] = [".screen .address[role]", ".screen .address[aria-hidden]"];
  assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".screen .address[role]")].map((one) => one.getAttribute("aria-label"))), [whole]);
  assert.equal(await page.call(APP, () => [...document.querySelectorAll(".screen .address")].map(({ textContent }) => textContent).join("")), whole);
  await presses(".screen");
  await page.waitFor(APP, "the keyboard back", () => document.activeElement?.className === "types");
  for (const part of [START, LATER]) {
    await presses(part);
    await asks(whole);
    await page.waitFor(APP, "the program with the keyboard it had", () => document.activeElement?.className === "types");
  }
  await shoot("address");
  await page.key("Control+m");
  await page.waitFor(APP, "the keyboard on the page", () => document.activeElement?.className === "screen");
  await page.key("Tab");
  assert.equal(await page.call(APP, () => document.activeElement.getAttribute("aria-label")), whole);
  await page.key("Enter");
  await asks(whole);
  await page.waitFor(APP, "the keyboard at the address", (whole) => document.activeElement?.getAttribute("aria-label") === whole, whole);
  // Whoever marks it to copy it opens nothing.
  await page.call(APP, (START) => {
    getSelection().selectAllChildren(document.querySelector(START));
    document.querySelector(START).click();
  }, START);
  await sleep(300);
  assert.equal(await page.call(KERNEL, () => document.querySelector("header aside").hidden), true);
  await page.call(APP, () => getSelection().removeAllRanges());
  assert.deepEqual(typed, []);
  step("the address is pressed in any of its rows, and come to by the keyboard, and the host asks about it, whole, before anything opens");

  // ── the keyboard ────────────────────────────────────────────
  await presses(".screen");
  await page.waitFor(APP, "the keyboard back", () => document.activeElement?.className === "types");
  await page.key("Tab");
  await page.type("ab");
  await until("what was typed", () => typed.join("") === "\tab");
  assert.equal((await see()).at, "types");
  await page.key("Control+m");
  await page.waitFor(APP, "the keyboard on the page", () => document.activeElement?.className === "screen");
  // The address is first, and then what is beneath the screen.
  for (let nth = 0; nth < 2; nth++) await page.key("Tab");
  const next = await page.call(APP, () => ({ isIn: document.querySelector(".typing").contains(document.activeElement), is: document.activeElement?.tagName }));
  assert.deepEqual(next, { isIn: false, is: "BUTTON" });
  assert.equal(typed.join(""), "\tab");
  // Back to the screen, and from there into it again, where nothing is typed but what its person types.
  for (let nth = 0; nth < 3; nth++) await page.key("Shift+Tab");
  await page.waitFor(APP, "the keyboard back", () => document.activeElement?.className === "types");
  await page.type("in again");
  await page.key("Shift+Tab");
  await until("what was typed then", () => typed.join("") === "\tabin again\u001b[Z");
  step("the program has Tab too while it has the keyboard, and Ctrl+M gives it back to the page, where Tab goes on and Shift+Tab leads back");

  // ── its size ────────────────────────────────────────────────
  const before = sizes.at(-1);
  const told = sizes.length;
  await page.resize(760, 700);
  await until("the program's new size", () => sizes.at(-1).columns !== before.columns);
  assert.equal(sizes.length, told + 1, "it is told once, when the window keeps its size");
  await sleep(200);
  await even("another window");
  assert.ok((await page.call(APP, marked)).includes(whole));
  await page.resize(390, 800);
  await until("a phone's size", () => sizes.at(-1).columns < 60);
  await sleep(200);
  await even("a phone");
  await shoot("phone");
  await addressed(LATER);
  await presses(LATER);
  await asks(whole);
  await page.resize(1100, 900);
  await until("the first size again", () => sizes.at(-1).columns === before.columns);
  await ends();
  step("its size follows the window, the program is told of it once it is still, and what it wrote is broken where its screen breaks it");

  // ── the other sign-ins ──────────────────────────────────────
  for (const [program, known] of [["claude-code", "https://claude.ai/oauth/authorize?"], ["openai-codex", "https://auth.openai.com/codex/device"], ["antigravity", "https://accounts.google.com/o/oauth2/auth?"]]) {
    await opens("Open terminal", ({ writes }) => void writes(login(program)));
    await sees(program, known);
    const [whole] = /https:\/\/[^\s\u001b]+/.exec(login(program).replace(/\u001b\]8;[^\u0007]*\u0007/g, ""));
    await addressed(START);
    await presses(START);
    await asks(whole);
    await ends();
  }
  step("so is the address of each other sign-in, by its letters and not by what the program says of them");

  // ── a longer menu, and one that is come back to ─────────────
  await opens("Open terminal", (to) => opencode({ writes: (text) => to.writes(text) }));
  await sees("the longer menu", "● OpenCode");
  await even("letters that are no letters");
  await shoot("longer");
  for (let nth = 0; nth < 3; nth++) await page.key("ArrowDown");
  await sees("the fourth of it", "● Anthropic");
  at.writes("\u001b[6n");
  await until("where its cursor is", () => typed.at(-1)?.endsWith("R"));
  await page.call(APP, click, "button", "Stop watching");
  const asked = typed.length;
  await page.call(APP, () => [...document.querySelectorAll("button")].find((made) => made.textContent.startsWith("Watch the one opened")).click());
  await sees("it as it was left", "● Anthropic");
  await sleep(800);
  assert.equal(typed.length, asked, "what it asked before is not answered once more");
  await ends();
  step("a longer menu is moved through alike, and whoever comes back to one that runs finds it as it stands, with nothing typed there for them");

  // ── a program that means ill ────────────────────────────────
  await page.call(APP, () => void (globalThis.alert = () => (globalThis.reached = true)));
  const title = await page.call(APP, () => document.title);
  await opens("Open terminal", ({ writes }) => void writes(ILL));
  await sees("what it wrote", "safe exe.gnp");
  await sleep(300);
  assert.deepEqual(await page.call(APP, strangers), []);
  for (const text of ["https://accounts.google.com@evil.example/", "https://\u0430ccounts.google.com/", "https://accounts.google.com/\u200bevil", "\u001b]8;;https://evil.example/\u0007Sign in\u001b]8;;\u0007"]) at.writes(`${text}\r\n`);
  await sees("what is no address", "Sign in");
  assert.deepEqual(await page.call(APP, strangers), [], "what is drawn to look like an address is the letters it is");
  assert.ok((await see()).now.includes('<img src=x onerror=alert(1)><script>alert(1)</script><a href="https://evil.example">a</a>'), "markup is letters");
  assert.deepEqual([await page.call(APP, () => document.title), await page.call(APP, () => globalThis.reached === true), typed], [title, false, []]);
  assert.doesNotMatch(await page.call(APP, marked), /hidden/);
  await shoot("ill");
  at.writes(`${"\u001b[2J\u001b[H!".repeat(1_000)}last of them`);
  await sees("the last", "!last of them");
  step("a program that writes markup, a link, a title, a sound, words for the clipboard and questions has letters on its own screen and nothing else");

  // ── a few bytes that ask for very much ──────────────────────
  /** Counts from now on how long the page stands still at most, and says it in the end. */
  const counts = async () => {
    await page.call(APP, () => {
      const frames = (globalThis.frames = { longest: 0, last: performance.now() });
      const frame = (now) => {
        [frames.longest, frames.last] = [Math.max(frames.longest, now - frames.last), now];
        if (!frames.isOver) requestAnimationFrame(frame);
      };
      requestAnimationFrame(frame);
    });
    return async () => {
      const { longest } = await page.call(APP, () => Object.assign(globalThis.frames, { isOver: true }));
      assert.ok(longest < 1_000, `the page stood still for ${Math.round(longest)} ms`);
      return Math.round(longest);
    };
  };
  await presses(".screen");
  await page.waitFor(APP, "the keyboard back", () => document.activeElement?.className === "types");
  const few = await counts();
  for (const over of ENDLESS) at.writes(over.repeat(100));
  at.writes("\u001bc".repeat(50_000));
  at.writes("still here");
  await page.key("ArrowDown");
  await until("a key meanwhile", () => typed.at(-1) === "\u001b[B");
  await sees("what came after it", "still here");
  await page.call(APP, click, "button", "Stop watching");
  await page.call(APP, () => [...document.querySelectorAll("button")].find((made) => made.textContent.startsWith("Watch the one opened")).click());
  await sees("it once more", "still here");
  step(`a number in it counts for no more than there is room for, and the page goes on meanwhile (at most ${await few()} ms apart), for whoever comes back too`);

  // ── a flood ─────────────────────────────────────────────────
  const much = await counts();
  const parts = 40;
  for (let nth = 1; nth <= parts; nth++) at.writes(`\u001b[31m${nth} ${"flood ".repeat(12)}\u001b[0m\r\n`.repeat(5_000));
  at.writes("\r\nit is over\r\n");
  // How long all of it takes is the machine's affair. The page's is that it goes on, part after part.
  for (let part = 0; part < parts; ) {
    part = await page.waitFor(APP, `more of the flood than part ${part}, or its end`, (was, parts) => {
      const now = document.querySelector(".screen .lines").children[1].textContent;
      const is = now.includes("it is over") ? parts : Math.max(...[...now.matchAll(/(\d+) flood/g)].map(([, nth]) => Number(nth)));
      return is > was && is;
    }, part, parts);
  }
  await sees("the end of the flood", "it is over");
  const longest = await much();
  const left = await see();
  assert.ok(left.past <= 2_000, `${left.past} rows are kept`);
  await presses(".screen");
  // A letter brings the end into sight, as any key does.
  await page.call(APP, () => document.querySelector(".screen").scrollBy(0, -400));
  await page.waitFor(APP, "the way back to the end", () => document.querySelector(".to-end").hidden === false);
  await page.type("q");
  await page.waitFor(APP, "the end in sight", () => {
    const { scrollTop, scrollHeight, clientHeight } = document.querySelector(".screen");
    return scrollTop >= scrollHeight - clientHeight - 2;
  });
  await page.key("ArrowUp");
  await until("a key after it", () => typed.at(-1) === "\u001b[A");
  at.ends("It ended with status 0.");
  await page.waitFor(APP, "its end", () => document.querySelector(".terminal-view > p.quiet[role]").textContent === "It ended with status 0.");
  assert.ok((await see()).now.includes("it is over"), "what it wrote last stays");
  step(`16 megabytes at once leave the last 2,000 rows, a page that is drawn meanwhile (at most ${longest} ms apart) and a program that still takes keys`);

  // ── what is pasted ──────────────────────────────────────────
  await page.call(APP, click, "button", "Stop watching");
  await opens("Open terminal", ({ writes }) => void writes("Paste code here > "));
  await sees("the prompt", "Paste code here");
  const pastes = (text) => page.call(APP, (text) => {
    const clipboardData = new DataTransfer();
    clipboardData.setData("text/plain", text);
    const pasted = new ClipboardEvent("paste", { clipboardData, bubbles: true, cancelable: true });
    // Not every browser lets a script hand over what is pasted.
    if (!pasted.clipboardData?.getData("text/plain")) Object.defineProperty(pasted, "clipboardData", { value: clipboardData });
    document.querySelector(".types").dispatchEvent(pasted);
  }, text);
  await pastes("code-123\n");
  await until("the code", () => typed.join("") === "code-123");
  await pastes("one\ntwo\n");
  await page.waitFor(APP, "the question", () => document.querySelector(".pasting")?.textContent.startsWith("Paste these 2 lines?"));
  await shoot("pasting");
  assert.equal(typed.join(""), "code-123");
  await page.call(APP, click, "button", "Paste 2 lines");
  await until("both", () => typed.join("") === "code-123one\rtwo");
  const isThere = await page.call(APP, () => document.querySelector(".keys").checkVisibility());
  assert.equal(isThere, ENGINE === "chromium");
  if (isThere) {
    await presses('.keys button[aria-label="Down"]');
    await until("its key", () => typed.at(-1) === "\u001b[B");
    assert.equal((await see()).at, "types", "the keyboard stays where it was");
  }
  step("a code that is pasted goes as it is, two lines are asked about first, and where there may be no keyboard a row of keys stands by");
});
