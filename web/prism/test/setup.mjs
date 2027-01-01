// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Somebody who has a plan for a program and has never seen CYFR sets their
// Aqua up, in a real browser: they are led there, sign once, and come back to
// the window they left. An install goes on though the page is loaded anew, the
// program's own sign-in has the keyboard, and then their Aqua uses it.
//
//   node build.mjs && [ENGINE=firefox|webkit] node test/setup.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { click, proof, says, until } from "./browser.mjs";
import { ENGINE, engine } from "./engines.mjs";
import { APP, CARD, FORM, GUARD_MS, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** In the application: the window as it stands, or nothing where none is open. */
const standing = () => {
  const made = document.querySelector("dialog.window[open]");
  if (!made) return undefined;
  const isSeen = (one) => one.getClientRects().length > 0;
  const { left, right, top, bottom } = made.getBoundingClientRect();
  return {
    title: made.querySelector("h2").textContent,
    steps: [...made.querySelectorAll(".step")].filter(isSeen).map((step) => [step.dataset.stands, step.querySelector(".step-head .quiet").textContent]),
    asks: [...made.querySelectorAll(".window-asks p")].filter(isSeen).map(({ textContent }) => textContent).join(""),
    buttons: [...made.querySelectorAll("button")].filter((one) => isSeen(one) && !one.disabled).map(({ textContent }) => textContent),
    isAt: made.contains(document.activeElement),
    isTyping: document.activeElement?.className === "types",
    fits: left >= 0 && top >= 0 && right <= innerWidth && bottom <= innerHeight && [...made.querySelectorAll("button")].filter(isSeen).every((one) => one.getBoundingClientRect().right <= right),
  };
};
/** In the application: how the row of `title` stands, by its word and its next step. */
const inRow = (title) => {
  const row = [...document.querySelectorAll(".row")].find((row) => row.querySelector("strong")?.textContent === title);
  return row && [row.querySelector(".pill")?.textContent, row.querySelector(".next-step button")?.textContent];
};

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), bare: true, programs: [] }));
  home.programs.installs = 6_000;
  const page = keep(await engine());
  const { sign } = person(page, KERNEL);
  const see = () => page.call(APP, standing);
  const sees = (what, is) => until(what, async () => {
    const now = await see().catch(() => undefined);
    return is(now) && (now ?? true);
  });
  const shoot = async (name) => {
    if (!pictures || ENGINE !== "chromium") return;
    for (const [where, width, height] of [["desk", 1280, 900], ["phone", 390, 844]]) {
      await page.resize(width, height);
      // A terminal takes its new size once the window has kept it.
      await sleep(700);
      for (const [when, scheme] of [["day", "light"], ["night", "dark"]]) {
        await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
        await sleep(150);
        await writeFile(join(pictures, `${name}-${where}-${when}.png`), await page.screenshot());
      }
    }
    await page.devtools("Emulation.setEmulatedMedia", { features: [] });
    await page.resize(1280, 900);
  };
  const ready = () => page.call(APP, () => document.getElementById("aqua-ready")?.textContent);
  const press = (selector, label) => page.call(APP, click, selector, label);
  /** Nothing of the page reaches past the screen of a phone, with the window or without. */
  const isNarrow = async (what) => {
    await page.resize(390, 844);
    await sleep(150);
    assert.deepEqual(await page.call(APP, () => [document.documentElement.scrollWidth - innerWidth, [...document.querySelectorAll(".window-body")].every((one) => one.scrollWidth <= one.clientWidth)]), [0, true], what);
    const now = await see();
    if (now) assert.equal(now.fits, true, what);
    await page.resize(1280, 900);
  };

  await page.resize(1280, 900);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".page h1")?.textContent === "Today");
  await press(".rail button", "Settings");
  await press(".sections button", "Your Aqua");
  await page.waitFor(APP, "the two steps", () => document.querySelectorAll(".page .steps .step").length === 2 && document.getElementById("aqua-ready")?.textContent === "Not set up");
  await page.waitFor(APP, "the crew, which has nothing to answer by", () => document.querySelector(".row .setting-meta")?.textContent === "Not set up");
  await shoot("aqua-1-nothing-connected");
  await isNarrow("the page that leads");
  step("whoever has nothing connected is led to it in two steps");

  // ── installed, for one signature ───────────────────────────
  await page.call(APP, () => [...document.querySelectorAll("button")].find((one) => one.getAttribute("aria-label") === "Set up Claude Code").click());
  const first = await sees("the window", (now) => now?.buttons.includes("Install"));
  assert.deepEqual([first.title, first.steps, first.isAt], ["Set up Claude Code", [["now", ""], ["later", ""]], true]);
  await shoot("window-1-to-install");
  await isNarrow("the window");
  await press(".window button", "Install");
  await page.waitFor(KERNEL, "the card", says, CARD, "Add this program");
  const card = await page.call(KERNEL, () => document.querySelector("dialog.system").textContent);
  for (const fact of ["claude-code", "cyfr-claude-code claude", "Every public host", "Kept, up to 5120 megabytes"]) assert.ok(card.includes(fact), fact);
  // It takes no answer before it stood still for as long as its guard, which an engine that draws slowly begins late.
  await until("the card, signed for", async () => {
    await sleep(GUARD_MS);
    await page.call(KERNEL, () => {
      const made = document.querySelector("dialog.system");
      made.scrollTop = made.scrollHeight;
      [...made.querySelectorAll("button")].find((one) => one.textContent === "Sign" && !one.disabled)?.click();
    }).catch(() => undefined);
    await sleep(GUARD_MS);
    return page.call(KERNEL, (selector) => document.querySelector(selector) === null, CARD).catch(() => true);
  });
  await sign();
  const going = await sees("the window, open again", (now) => now?.steps[0]?.[1] === "Installing…");
  assert.equal(going.title, "Set up Claude Code");
  // The keyboard is at the step that goes on, and what comes next is after that.
  await page.waitFor(APP, "the keyboard at the step that goes on", () => document.hasFocus() && document.activeElement.querySelector(":scope.step h3")?.textContent === "Install");
  // The window says it, and nothing of the kernel's lies over that.
  assert.equal(await page.call(KERNEL, (selector) => document.querySelector(selector) === null, FORM), true);
  await shoot("window-2-installing");
  step("the page comes back from the signature with the window open, and installs by itself");

  // ── left and come back to ──────────────────────────────────
  await page.goto(`${home.origin}/`);
  await page.waitFor(APP, "what goes on, by the home's word", (row) => JSON.stringify((0, eval)(`(${row})`)("Claude Code"))?.includes("Installing…"), String(inRow));
  assert.equal(await see(), undefined);
  await page.waitFor(APP, "its end", (row) => JSON.stringify((0, eval)(`(${row})`)("Claude Code")) === '["Needs sign-in","Sign in"]', String(inRow));
  step("loaded anew, the page says that it is installed still, and then what is next");

  // ── signed in to, by its own way ───────────────────────────
  // A page that is loaded anew leaves its sign-in open. The next one takes its place.
  for (const isLeft of [true, false]) {
    await press(".next-step button", "Sign in");
    await sees("its sign-in, with the keyboard", (now) => now?.title === "Sign in to Claude Code" && now.isTyping);
    assert.equal((await home.programs.answers("program.list", {})).ok.programs.programs[0].sessions.length, 1);
    if (!isLeft) break;
    await page.goto(`${home.origin}/`);
    await page.waitFor(APP, "what is next", (row) => JSON.stringify((0, eval)(`(${row})`)("Claude Code")) === '["Needs sign-in","Sign in"]', String(inRow));
  }
  await page.waitFor(APP, "what it asks for", () => document.querySelector(".screen")?.textContent.includes("Paste code here"));
  assert.match(await page.call(APP, () => document.querySelector(".window").textContent), /Your keys go to Claude Code\./);
  await shoot("window-3-signing-in");
  await isNarrow("the sign-in");
  // Escape is the program's. Somebody who left the terminal closes the window by it.
  await page.key("Escape");
  await sleep(150);
  assert.equal((await see())?.isTyping, true);
  await page.type("the-code");
  await page.key("Enter");
  const done = await sees("the steps, both done", (now) => now?.asks === "Use Claude Code for your Aqua?");
  // The keyboard was in the terminal, which is gone: it is at what the window asks.
  assert.equal(await page.call(APP, () => document.activeElement.textContent), "Use it");
  assert.deepEqual(done.steps, [["done", "Version 2.1.358"], ["done", "Ready · Max"]]);
  await shoot("window-4-done");
  await isNarrow("the question");
  step("the program's sign-in has the keyboard, Escape too, and the steps are back once it is done");

  // ── used ───────────────────────────────────────────────────
  await page.key("Enter");
  await sees("that it is used", (now) => now?.asks === "Your Aqua uses Claude Code.");
  await page.waitFor(APP, "the keyboard at what took its place", () => document.activeElement.textContent === "Ask Aqua");
  await page.key("Escape");
  await sees("the page", (now) => now === undefined);
  await until("the Aqua, ready", async () => (await ready()) === "Ready");
  // What opened the window is folded away by now: the keyboard is at what there is to do.
  await page.waitFor(APP, "the keyboard at the Aqua", () => document.activeElement.textContent === "Ask Aqua");
  await page.waitFor(APP, "the crew as it is now", () => document.querySelector(".row .setting-meta")?.textContent === "Claude Code");
  assert.deepEqual(await page.call(APP, () => [document.querySelector(".steps").hidden, document.getElementById("aqua-connect").tagName, document.getElementById("aqua-crew").querySelector("h2").textContent]), [true, "DETAILS", "Crew"]);
  await shoot("aqua-3-ready");
  await isNarrow("the page that is set up");
  await press(".sections button", "Programs");
  await page.waitFor(APP, "the programs", () => document.querySelector("#programs-list .pill")?.textContent === "Ready · Max");
  await shoot("programs-1-one-there");
  await isNarrow("the programs");
  await press(".page-head button", "Refresh");
  step("the Aqua uses it, and says that it is ready");
}, 120_000);
