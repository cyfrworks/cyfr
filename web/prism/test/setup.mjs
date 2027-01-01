// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Somebody who has a plan for a program and has never seen CYFR sets their
// Aqua up, in a real browser: they are led there, sign once, and come back to
// the window they left. An install goes on though the page is loaded anew, the
// program's own sign-in has the keyboard, and then their Aqua uses it. What
// it uses stays to choose on its page: another program and back. One whose
// sign-in ran out is signed in to again from Today, with nothing to open on
// the way, and a turn that fails for its program has the page of the programs
// say what the thread said.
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
  // Its person has said nothing here yet: today's thread begins with what their Aqua needs.
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), bare: true, unused: true, programs: [] }));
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
  // What opened the window is there no more: the keyboard is at what there is to do.
  await page.waitFor(APP, "the keyboard at the Aqua", () => document.activeElement.textContent === "Ask Aqua");
  await page.waitFor(APP, "the crew as it is now", () => document.querySelector(".row .setting-meta")?.textContent === "Claude Code");
  assert.deepEqual(await page.call(APP, () => [document.querySelector(".steps").hidden, document.getElementById("aqua-connect").tagName, document.getElementById("aqua-crew").querySelector("h2").textContent]), [true, "SECTION", "Crew"]);
  await shoot("aqua-3-ready");
  await isNarrow("the page that is set up");
  await press(".sections button", "Programs");
  await page.waitFor(APP, "the programs", () => document.querySelector("#programs-list .pill")?.textContent === "Ready · Max");
  await shoot("programs-1-one-there");
  await isNarrow("the programs");
  await press(".page-head button", "Refresh");
  step("the Aqua uses it, and says that it is ready");

  // ── changed, and back ──────────────────────────────────────
  const [READY, SIGNED_OUT] = [{ is: "available", version: "2.1.358", account: { is: "signed_in", plan: "Plus" } }, { is: "available", version: "2.1.358", account: { is: "signed_out" } }];
  // A second program is there and signed in to.
  await home.programs.answers("program.create", { program: "openai-codex", way: "brain", command: "cyfr-codex codex", folder: { kept: { megabytes: 5120 } } });
  home.programs.standsAs("openai-codex", READY);
  /** In the application: what the Aqua's page says of what it uses. */
  const uses = () => {
    const part = document.getElementById("aqua-connect");
    const [which, model] = part?.querySelectorAll(".choice select") ?? [];
    const row = part?.querySelector(".rows .row");
    return part && which && {
      head: part.querySelector("h2")?.textContent,
      offered: [...which.options].map(({ textContent }) => textContent),
      chosen: which.selectedOptions[0]?.textContent,
      model: model?.selectedOptions[0]?.textContent,
      inUse: row ? [row.querySelector("strong")?.textContent, row.querySelector(".pill")?.textContent, row.querySelector(".next-step button")?.textContent ?? null] : null,
      ways: [...part.querySelectorAll(":scope > .acts button")].map(({ textContent }) => textContent),
      folds: document.querySelectorAll(".page details.fold").length,
      crew: document.querySelector("#aqua-crew .row .setting-meta")?.textContent,
      ready: document.getElementById("aqua-ready")?.textContent,
      isSeen: row ? row.getBoundingClientRect().bottom <= innerHeight : false,
    };
  };
  const ALWAYS = ["A reagent of your own", "CYFR’s default: gpt-5.2, through r:local.openai"];
  const chooses = (title) => page.call(APP, (title) => {
    const which = document.querySelector("#aqua-connect .choice select");
    which.value = [...which.options].find(({ textContent }) => textContent === title).value;
    which.dispatchEvent(new Event("change", { bubbles: true }));
  }, title);
  const used = (what, is) => until(what, async () => {
    const now = await page.call(APP, uses).catch(() => undefined);
    return now && is(now) && now;
  });
  await press(".sections button", "Your Aqua");
  let now = await used("the choice, with both programs", (now) => now.offered.includes("OpenAI Codex") && now.chosen === "Claude Code" && now.inUse?.[1] === "Ready · Max");
  assert.deepEqual([now.head, now.offered, now.model, now.inUse, now.ways, now.folds, now.ready], ["What your Aqua uses", ["Claude Code", "OpenAI Codex", ...ALWAYS], "Its default model, Opus", ["Claude Code", "Ready · Max", null], ["Open Programs", "Open Credentials"], 0, "Ready"]);
  await chooses("OpenAI Codex");
  await press("#aqua-connect .choice button", "Save");
  now = await used("that it uses the other", (now) => now.inUse?.[0] === "OpenAI Codex" && now.crew === "OpenAI Codex");
  assert.deepEqual([now.chosen, now.inUse, now.ready], ["OpenAI Codex", ["OpenAI Codex", "Ready · Plus", null], "Ready"]);
  assert.match(await page.call(APP, () => document.querySelector(".page .feedback")?.textContent ?? ""), /^Your Aqua uses OpenAI Codex from your next message\.$/);
  await chooses("Claude Code");
  await press("#aqua-connect .choice button", "Save");
  now = await used("that it uses the first again", (now) => now.inUse?.[0] === "Claude Code" && now.crew === "Claude Code");
  assert.deepEqual([now.chosen, now.inUse, now.ready], ["Claude Code", ["Claude Code", "Ready · Max", null], "Ready"]);
  await shoot("aqua-4-set-up");
  await isNarrow("the page with the choice");
  step("what the Aqua uses is changed where it stands, to another program that is ready and back");

  // ── its sign-in ran out ────────────────────────────────────
  home.programs.standsAs("claude-code", SIGNED_OUT);
  await page.goto(`${home.origin}/`);
  // It opens where its person was, and says there what the program says by now.
  await page.waitFor(APP, "the page it was on", () => document.querySelector(".page h1")?.textContent === "Your Aqua" && document.getElementById("aqua-ready")?.textContent === "Needs sign-in");
  await press(".thread-link", "Today");
  await page.waitFor(APP, "today's thread", () => document.querySelector(".page h1")?.textContent === "Today");
  await page.waitFor(APP, "what Today says of it", () => [...document.querySelectorAll(".page p")].some((one) => one.textContent === "Your Aqua can’t reply yet. Claude Code: Needs sign-in."));
  await press("button", "Set up your Aqua");
  // The one thing to do is in sight as the page stands, with nothing to unfold.
  now = await used("what is next about it", (now) => now.inUse?.[2] === "Sign in");
  assert.deepEqual([now.ready, now.chosen, now.inUse, now.isSeen, now.folds], ["Needs sign-in", "Claude Code", ["Claude Code", "Needs sign-in", "Sign in"], true, 0]);
  assert.equal(await page.call(APP, () => [...document.querySelectorAll(".page-head button")].find((one) => one.textContent === "Ask Aqua")?.disabled), true);
  await shoot("aqua-5-signed-out");
  await press("#aqua-connect .next-step button", "Sign in");
  await sees("its sign-in, with the keyboard", (now) => now?.title === "Sign in to Claude Code" && now.isTyping);
  await page.waitFor(APP, "what it asks for", () => document.querySelector(".screen")?.textContent.includes("Paste code here"));
  await page.type("the-code");
  await page.key("Enter");
  await sees("that it is signed in", (now) => now === undefined || now.steps[1]?.[0] === "done");
  await page.key("Escape");
  await sees("the page", (now) => now === undefined);
  now = await used("that it is ready again", (now) => now.inUse?.[1] === "Ready · Max");
  assert.deepEqual([now.ready, now.inUse], ["Ready", ["Claude Code", "Ready · Max", null]]);
  step("an Aqua whose program is signed out is led from Today to Sign in, which stands in sight, and is ready after");

  // ── a turn that fails for its program ──────────────────────
  // It runs out again, and nothing here is told: every page says what the program said last.
  home.programs.standsAs("claude-code", SIGNED_OUT);
  await press(".sections button", "Programs");
  await page.waitFor(APP, "what it said last", (row) => JSON.stringify((0, eval)(`(${row})`)("Claude Code")) === '["Ready · Max",null]', String(inRow).replace("?.textContent]", "?.textContent ?? null]"));
  await press(".thread-link", "Today");
  await page.waitFor(APP, "the message box", () => document.querySelector(".composer textarea") !== null);
  await page.call(APP, () => document.querySelector(".composer textarea").focus());
  await page.type("Are you there?");
  await page.key("Enter");
  await page.waitFor(APP, "why it could not answer", () => /couldn’t answer\. The program it uses isn’t signed in\./.test(document.querySelector(".turn")?.textContent ?? ""));
  await press(".turn button", "Open Programs");
  // The page the thread leads to says what the thread said, and has the way to put it right.
  await page.waitFor(APP, "what the thread said, on the page of the programs", (row) => JSON.stringify((0, eval)(`(${row})`)("Claude Code")) === '["Needs sign-in","Sign in"]', String(inRow));
  await press(".sections button", "Your Aqua");
  now = await used("the same on the Aqua's page", (now) => now.inUse?.[2] === "Sign in");
  assert.deepEqual([now.ready, now.inUse], ["Needs sign-in", ["Claude Code", "Needs sign-in", "Sign in"]]);
  step("a turn that fails for its program has Programs and the Aqua's page say what the thread said, with Sign in");
}, 120_000);
