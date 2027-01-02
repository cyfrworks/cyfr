// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Somebody who has a plan for a program and has never seen CYFR sets their
// Aqua up, in a real browser: they are led there, sign once, and come back to
// the window they left. An install goes on though the page is loaded anew, the
// program's own sign-in has the keyboard, and then one press adds the first of
// their crew, who is their Aqua by that. Another is added, and the role goes
// to them and back in one press each. One who adds a key is asked for it alone,
// and is then at what is left to do. One whose sign-in ran out is signed in
// to again from Today, with nothing to open on the way, and a turn that fails
// for its program has the page of the programs say what the thread said.
//
//   node build.mjs && [ENGINE=firefox|webkit] node test/setup.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { click, proof, says, until } from "./browser.mjs";
import { ENGINE, engine } from "./engines.mjs";
import { APP, CARD, FORM, person, rests, say, send } from "./person.mjs";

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
  // The install goes on until it was seen twice: before the page is loaded anew, and after.
  const installed = Promise.withResolvers();
  home.programs.installs = installed.promise;
  const page = keep(await engine());
  const { sign, pressOnceFree } = person(page, KERNEL);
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
  /** In the application: the crew as the Aqua's page has it, each row by who it is, the marks beside them, what they use and the keys of the row. */
  const crew = () => {
    const part = document.getElementById("aqua-connect");
    if (!part || part.tagName !== "SECTION") return null;
    const rows = [...part.querySelectorAll(".row")].filter((row) => row.querySelector(".setting-meta")).map((row) => ({
      title: row.querySelector("strong")?.textContent,
      // The drop beside whoever is the Aqua by its word, where it is drawn and can be seen, and then what stands in words.
      pills: [...[...row.querySelectorAll(".aqua-mark")].filter((mark) => mark.checkVisibility() && mark.querySelector("svg path")).map((mark) => mark.getAttribute("aria-label")), ...[...row.querySelectorAll(".pill")].map(({ textContent }) => textContent)],
      uses: row.querySelector(".setting-meta > div")?.textContent,
      keys: [...row.querySelectorAll("button")].filter((one) => one.checkVisibility()).map((one) => one.textContent || one.title),
    }));
    const [first] = part.querySelectorAll(".row");
    return { head: part.querySelector("h2")?.textContent, rows, stepsHidden: document.querySelector(".steps").hidden, folds: document.querySelectorAll(".page details.fold").length, ready: document.getElementById("aqua-ready")?.textContent, isSeen: first ? first.getBoundingClientRect().bottom <= innerHeight : false };
  };
  const crewIs = (what, is) => until(what, async () => {
    const now = await page.call(APP, crew).catch(() => null);
    return now && is(now) && now;
  });
  /** Nothing of the page reaches past the screen of a phone, with the window or without. */
  const isNarrow = async (what) => {
    await page.resize(390, 844);
    // Of its new size a page hears as it is drawn next, and a terminal takes its own after that.
    await page.waitFor(APP, "the page as wide as a phone", () => innerWidth === 390);
    await page.call(APP, () => new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn))));
    await page.waitFor(APP, `${what} within a phone's width`, () => document.documentElement.scrollWidth === innerWidth && [...document.querySelectorAll(".window-body")].every((one) => one.scrollWidth <= one.clientWidth));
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
  await page.waitFor(APP, "the second step, which waits", () => document.getElementById("aqua-crew")?.dataset.stands === "later" && document.getElementById("aqua-crew").querySelector("h2").textContent === "Add your first crew member");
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
  for (const fact of ["claude-code", "cyfr-claude-code claude", "Every public host", "Kept, up to 5,120 megabytes"]) assert.ok(card.includes(fact), fact);
  await page.call(KERNEL, () => {
    const made = document.querySelector("dialog.system");
    made.scrollTop = made.scrollHeight;
  });
  await page.waitFor(KERNEL, "the card read to its end", () => !document.querySelector("dialog.system").hasAttribute("data-unread"));
  await pressOnceFree("dialog.system button", "Sign");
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
  // The page says that it installs as it asks the home for it: what goes on without the page is what the home has heard.
  await until("the home at it", () => home.heard.some((text) => JSON.parse(text).op === "program.install"));
  await page.goto(`${home.origin}/`);
  await page.waitFor(APP, "what goes on, by the home's word", (row) => JSON.stringify((0, eval)(`(${row})`)("Claude Code"))?.includes("Installing…"), String(inRow));
  assert.equal(await see(), undefined);
  installed.resolve();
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
  await until("that the program has it", () => home.heard.map((text) => JSON.parse(text)).some(({ op, args }) => op === "program.input" && args.input.base64 === btoa("\x1b")));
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
  // Who has the role by that press is said by name.
  await sees("that it is used", (now) => now?.asks === "Claude Code is your Aqua from your next message. You can change that name under Settings → Your Aqua.");
  await page.waitFor(APP, "the keyboard at what took its place", () => document.activeElement.textContent === "Ask Aqua");
  await page.key("Escape");
  await sees("the page", (now) => now === undefined);
  await until("the Aqua, ready", async () => (await ready()) === "Ready");
  // What opened the window is there no more: the keyboard is at what there is to do.
  await page.waitFor(APP, "the keyboard at the Aqua", () => document.activeElement.textContent === "Ask Aqua");
  // The one press added the first of the crew, called as the program is, who is the Aqua by that.
  let now = await crewIs("the crew as it is now", (now) => now.rows.length === 1 && now.rows[0].uses === "Claude Code · Opus");
  assert.deepEqual([now.head, now.rows, now.stepsHidden, now.folds], ["Crew", [{ title: "Claude Code", pills: ["Aqua", "Ready · Max"], uses: "Claude Code · Opus", keys: ["Change Claude Code’s avatar", "Change"] }], true, 0]);
  await shoot("aqua-3-ready");
  await isNarrow("the page that is set up");
  await press(".sections button", "Programs");
  await page.waitFor(APP, "the programs", () => document.querySelector("#programs-list .pill")?.textContent === "Ready · Max");
  await shoot("programs-1-one-there");
  await isNarrow("the programs");
  await press(".page-head button", "Refresh");
  step("the Aqua uses it, and says that it is ready");

  // ── the role goes to another, and back ─────────────────────
  const [READY, SIGNED_OUT] = [{ is: "available", version: "0.141.0", account: { is: "signed_in", plan: "Plus" } }, { is: "available", version: "2.1.358", account: { is: "signed_out" } }];
  // A second program is there and signed in to.
  await home.programs.answers("program.create", { program: "openai-codex", way: "brain", command: "cyfr-codex codex", folder: { kept: { megabytes: 5120 } } });
  home.programs.standsAs("openai-codex", READY);
  await press(".sections button", "Your Aqua");
  await crewIs("the crew", (now) => now.rows.length === 1);
  // Another of the crew is added by the same form: a name, what they use, and which model.
  await page.call(APP, () => [...document.querySelectorAll("#aqua-connect summary")].find((one) => one.textContent === "Add a crew member").click());
  await page.waitFor(APP, "what there is to choose", () => [...document.querySelectorAll("#aqua-connect details.form .choice select option")].some(({ textContent }) => textContent === "OpenAI Codex"));
  assert.deepEqual(await page.call(APP, () => {
    const form = [...document.querySelectorAll("#aqua-connect details.form")].find((one) => one.querySelector("summary").textContent === "Add a crew member");
    const seen = (one) => one.checkVisibility();
    return [[...form.querySelectorAll("label > span")].filter(seen).map(({ textContent }) => textContent), [...form.querySelectorAll(".choice select")[0].options].map(({ textContent }) => textContent), form.querySelector("details.advanced").open];
  }), [["Name", "Uses", "Model"], ["Claude Code", "OpenAI Codex", "Your own reagent"], false]);
  await page.call(APP, () => {
    const form = [...document.querySelectorAll("#aqua-connect details.form")].find((one) => one.querySelector("summary").textContent === "Add a crew member");
    const [name] = form.querySelectorAll("input");
    name.value = "Luca";
    name.dispatchEvent(new Event("input", { bubbles: true }));
    const [which] = form.querySelectorAll(".choice select");
    which.value = [...which.options].find(({ textContent }) => textContent === "OpenAI Codex").value;
    which.dispatchEvent(new Event("change", { bubbles: true }));
    [...form.querySelectorAll("button")].find((one) => one.textContent === "Add a crew member").click();
  });
  now = await crewIs("the two of them", (now) => now.rows.length === 2 && now.rows[1].uses === "OpenAI Codex · GPT-5.2 Codex" && now.rows[1].pills.includes("Ready · Plus"));
  assert.deepEqual(now.rows.map(({ title, pills, keys }) => [title, pills, keys.filter((key) => !/^Change/.test(key))]), [["Claude Code", ["Aqua", "Ready · Max"], []], ["Luca", ["Ready · Plus"], ["Make Aqua"]]]);
  await shoot("aqua-4-the-crew");
  await isNarrow("the page of the crew");
  // One press gives the role to the other, and one gives it back.
  await page.call(APP, () => [...document.querySelectorAll("button")].find((one) => one.getAttribute("aria-label") === "Make Luca your Aqua").click());
  now = await crewIs("that Luca is the Aqua", (now) => now.rows[1]?.pills.includes("Aqua"));
  assert.deepEqual([now.ready, now.rows.map(({ title, pills, keys }) => [title, pills, keys.filter((key) => !/^Change/.test(key))])], ["Ready", [["Claude Code", ["Ready · Max"], ["Make Aqua"]], ["Luca", ["Aqua", "Ready · Plus"], []]]]);
  assert.match(await page.call(APP, () => document.querySelector(".page .feedback")?.textContent ?? ""), /^Luca is your Aqua from your next message\.$/);
  await page.call(APP, () => [...document.querySelectorAll("button")].find((one) => one.getAttribute("aria-label") === "Make Claude Code your Aqua").click());
  now = await crewIs("that it is the first again", (now) => now.rows[0]?.pills.includes("Aqua"));
  assert.deepEqual(now.rows.map(({ title, pills }) => [title, pills]), [["Claude Code", ["Aqua", "Ready · Max"]], ["Luca", ["Ready · Plus"]]]);
  step("another of the crew is added, and the role of the Aqua goes to them and back, one press each");

  // ── its sign-in ran out ────────────────────────────────────
  home.programs.standsAs("claude-code", SIGNED_OUT);
  await page.goto(`${home.origin}/`);
  // It opens where its person was, and says there what the program says by now.
  await page.waitFor(APP, "the page it was on", () => document.querySelector(".page h1")?.textContent === "Your Aqua" && document.getElementById("aqua-ready")?.textContent === "Needs sign-in");
  await press(".thread-link", "Today");
  await page.waitFor(APP, "today's thread", () => document.querySelector(".page h1")?.textContent === "Today");
  await page.waitFor(APP, "what Today says of it", () => [...document.querySelectorAll(".page p")].some((one) => one.textContent === "Your Aqua can’t reply yet. Claude Code: Needs sign-in."));
  await press("button", "Set up your Aqua");
  // The one thing to do is in sight as the page stands, in the row of who is the Aqua, with nothing to unfold.
  now = await crewIs("what is next about it", (now) => now.rows[0]?.keys.includes("Sign in"));
  assert.deepEqual([now.ready, now.rows[0].pills, now.isSeen, now.folds], ["Needs sign-in", ["Aqua", "Needs sign-in"], true, 0]);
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
  now = await crewIs("that it is ready again", (now) => now.rows[0]?.pills.includes("Ready · Max"));
  assert.deepEqual([now.ready, now.rows[0].keys.includes("Sign in")], ["Ready", false]);
  step("an Aqua whose program is signed out is led from Today to Sign in, which stands in sight in their row, and is ready after");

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
  // Who could not answer is said by their own name.
  await page.waitFor(APP, "why it could not answer", () => /^Claude Code couldn’t answer\. The program isn’t signed in\./.test(document.querySelector(".turn")?.textContent ?? ""));
  await press(".turn button", "Open Programs");
  // The page the thread leads to says what the thread said, and has the way to put it right.
  await page.waitFor(APP, "what the thread said, on the page of the programs", (row) => JSON.stringify((0, eval)(`(${row})`)("Claude Code")) === '["Needs sign-in","Sign in"]', String(inRow));
  await press(".sections button", "Your Aqua");
  now = await crewIs("the same on the Aqua's page", (now) => now.rows[0]?.keys.includes("Sign in"));
  assert.deepEqual([now.ready, now.rows[0].pills], ["Needs sign-in", ["Aqua", "Needs sign-in"]]);
  step("a turn that fails for its program has Programs and the Aqua's page say what the thread said, with Sign in");

  // ── a place that was made this moment ──────────────────────
  {
    // Somebody new, who was invited and given a key for a service: nobody is their Aqua, so nothing is asked of any entry, and Today says what one press does.
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), bare: true, unused: true, guest: true, shared: true, programs: [] }));
    const asked = () => home.heard.map((text) => JSON.parse(text)).filter(({ t, op }) => t === "call" && op === "entry.inspect").length;
    await page.goto(`${home.origin}/login`);
    await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await page.call(KERNEL, click, "button", "Sign in");
    await person(page, KERNEL).sign();
    const says = () => page.call(APP, () => [...document.querySelectorAll(".first p")].map(({ textContent }) => textContent).join(" "));
    await page.waitFor(APP, "what Today says of the key", () => [...document.querySelectorAll(".first p")].some((one) => one.textContent === "@bob shares a key for OpenAI with you. Use it, and your Aqua can reply."));
    assert.equal(asked(), 0, "nothing is asked of an entry while nobody is the Aqua");
    // The entries of their place are not there for two seconds more. The press is taken all the same, and nothing says that anything couldn't be read.
    home.entriesIn(2_000);
    const began = Date.now();
    await press(".first button", "Use the key shared with you");
    let seen = "";
    await until("that their Aqua is ready", async () => {
      seen = await says();
      assert.doesNotMatch(seen, /couldn’t be read/);
      return seen.includes("Your Aqua is ready. Write below.");
    });
    assert.ok(Date.now() - began >= 1_900 && asked() >= 2, `it was waited for: ${Date.now() - began} ms, asked ${asked()} times`);
    // Its page says the same: the one who was added is the Aqua, by the key that is shared.
    await press("button", "Open Your Aqua");
    const crewed = await crewIs("the crew", (now) => now.rows.length === 1 && now.ready === "Ready");
    assert.deepEqual(crewed.rows.map(({ title, pills, uses }) => [title, pills, uses]), [["OpenAI", ["Aqua", "Shared with you"], "OpenAI · gpt-5.2"]]);
    // The line one writes into names who answers from that press on, with nothing loaded anew.
    await press(".thread-link", "Today");
    await page.waitFor(APP, "the line that names who answers", () => document.querySelector(".composer textarea")?.placeholder === "Say something to OpenAI");
    step("in a place that was made this moment, a key that is shared is used in one press: the entry that is not there yet is waited for, and nothing is said to have failed");
  }

  // ── a program ready, and nobody as the Aqua ────────────────
  {
    // Whoever pressed "Not now" at the end of a program's set-up stands so: what is left is adding the first of the crew.
    const READY = { is: "available", version: "2.1.358", account: { is: "signed_in", plan: "Max" } };
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), bare: true, unused: true, programs: [{ program: "claude-code", command: "cyfr-claude-code claude", ...READY }] }));
    await page.resize(1280, 900);
    await page.goto(`${home.origin}/login`);
    await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await page.call(KERNEL, click, "button", "Sign in");
    await person(page, KERNEL).sign();
    await page.waitFor(APP, "what Today says is left", () => [...document.querySelectorAll(".first p")].some((one) => one.textContent === "Add your first crew member, and your Aqua can reply."));
    assert.equal(await page.call(APP, () => [...document.querySelectorAll(".first p")].some((one) => /Connect a program/.test(one.textContent))), false, "nothing is said of connecting");
    await page.call(APP, () => [...document.querySelectorAll(".walkthrough-box button")].find((one) => one.textContent === "Skip")?.click());
    for (const [width, height] of [[1280, 900], [390, 844]]) {
      await page.resize(width, height);
      await page.call(APP, () => document.querySelector(".thread-link").click());
      await page.waitFor(APP, "today's thread", () => [...document.querySelectorAll(".first button")].some((one) => one.textContent === "Set up your Aqua" && one.checkVisibility()));
      await press(".first button", "Set up your Aqua");
      // The second step is in view, title and form and the key that adds, with the keyboard in the name, which is the program's.
      await page.waitFor(APP, "the keyboard in the second step's form", () => document.activeElement?.closest("#aqua-crew") && document.activeElement.closest("label")?.querySelector("span")?.textContent === "Name");
      assert.deepEqual(await page.call(APP, () => {
        const inView = (one) => {
          const { left, right, top, bottom } = one.getBoundingClientRect();
          const at = document.elementFromPoint((left + right) / 2, (top + bottom) / 2);
          return top >= 0 && bottom <= innerHeight && (at === one || one.contains(at));
        };
        const step = document.getElementById("aqua-crew");
        return [document.activeElement.value, step.dataset.stands, inView(step.querySelector("h2")), inView(document.activeElement), inView(step.querySelector("button.send"))];
      }), ["Claude Code", "now", true, true, true], `${width} by ${height}`);
    }
    step("with a program ready and nobody as the Aqua, Today says what is left to do, and leads to the second step with its form in view and the keyboard in it");
  }

  // ── a key from its row: the form knows the service, and the first step folds ──
  for (const [width, height] of [[1280, 900], [900, 800], [390, 844]]) {
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), bare: true, unused: true }));
    const someone = person(page, KERNEL);
    await page.resize(1280, 900);
    await page.goto(`${home.origin}/login`);
    await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await page.call(KERNEL, click, "button", "Sign in");
    await someone.sign();
    await page.waitFor(APP, "the walkthrough", () => [...document.querySelectorAll(".walkthrough-box button")].some((one) => one.textContent === "Skip"));
    await page.call(APP, () => [...document.querySelectorAll(".walkthrough-box button")].find((one) => one.textContent === "Skip").click());
    await page.resize(width, height);
    await page.waitFor(APP, "today's thread", () => [...document.querySelectorAll(".first button")].some((one) => one.textContent === "Set up your Aqua" && one.checkVisibility()));
    await press(".first button", "Set up your Aqua");
    await page.waitFor(APP, "the first step with all there is to connect", () => document.getElementById("aqua-connect")?.dataset.stands === "now" && document.querySelector("#aqua-connect .connects")?.checkVisibility() && [...document.querySelectorAll("#aqua-connect button")].some((one) => one.getAttribute("aria-label") === "Add a key for OpenAI"));
    if (pictures) await writeFile(join(pictures, `key-1-before-${width}.png`), await page.screenshot());
    await page.call(APP, () => [...document.querySelectorAll("#aqua-connect button")].find((one) => one.getAttribute("aria-label") === "Add a key for OpenAI").click());
    // The kernel's form asks for the key alone, in its name, and says where it goes. All else stands filled in under one fold.
    await page.waitFor(KERNEL, "the form for a key", says, FORM, "Add your OpenAI key");
    await page.waitFor(KERNEL, "the keyboard in the key", () => document.activeElement?.getAttribute("type") === "password");
    const asked = () => {
      const form = document.querySelector("dialog.form[open]");
      const fold = form.querySelector("details");
      const seen = [...form.querySelectorAll("input, select, textarea, button, summary")].filter((one) => one.checkVisibility({ visibilityProperty: true }) && (!fold.contains(one) || fold.open || one.tagName === "SUMMARY"));
      const inView = (one) => one.getBoundingClientRect().top >= 0 && one.getBoundingClientRect().bottom <= innerHeight;
      const [, name, hosts] = form.querySelectorAll("input");
      return { seen: seen.map((one) => one.textContent || one.closest("label")?.querySelector("span")?.textContent), says: document.getElementById(document.activeElement.getAttribute("aria-describedby"))?.textContent, open: fold.open, filled: [name.value, form.querySelector("select").value, hosts.value], fits: form.scrollWidth <= innerWidth && seen.every(inView) };
    };
    assert.deepEqual(await page.call(KERNEL, asked), { seen: ["API key", "More options", "Cancel", "Continue"], says: "CYFR sends it only to api.openai.com. It is encrypted before it leaves this page.", open: false, filled: ["OpenAI", "api_key", "api.openai.com"], fits: true }, `${width} by ${height}`);
    if (pictures) await writeFile(join(pictures, `key-2-form-${width}.png`), await page.screenshot());
    // What has to be filled in under the fold and is not opens it, and nothing is sent.
    await page.call(KERNEL, () => void (document.querySelector("dialog.form details input").value = ""));
    await page.call(KERNEL, send);
    await page.waitFor(KERNEL, "the fold, open by what is missing in it", () => document.querySelector("dialog.form details").open && document.querySelector("dialog.form[open] h2").textContent === "Add your OpenAI key");
    if (pictures) await writeFile(join(pictures, `key-2-form-more-options-${width}.png`), await page.screenshot());
    await page.call(KERNEL, () => {
      document.querySelector("dialog.form details input").value = "OpenAI";
      document.querySelector("dialog.form details summary").click();
    });
    await page.call(KERNEL, () => {
      const typed = document.querySelector("dialog.form input[type=password]");
      typed.value = "sk-proof-0123456789";
      typed.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await page.call(KERNEL, send);
    await page.waitFor(KERNEL, "the card for it", says, CARD, "Store this credential");
    assert.deepEqual(await page.call(KERNEL, () => [...document.querySelectorAll("dialog.system dt")].slice(0, 3).map((one) => [one.textContent, one.nextElementSibling.textContent])), [["Name", "OpenAI"], ["Kind", "API key"], ["CYFR sends it only to", "api.openai.com"]]);
    await page.call(KERNEL, () => {
      const made = document.querySelector("dialog.system");
      made.scrollTop = made.scrollHeight;
    });
    await page.waitFor(KERNEL, "the card read to its end", () => !document.querySelector("dialog.system").hasAttribute("data-unread"));
    await someone.pressOnceFree("dialog.system button", "Sign");
    // What is signed for is what the form showed. At one of the widths the home is a slow one from here on: its application speaks while the kernel still says that the change is being made, and has the keyboard once that is gone all the same.
    if (width === 900) home.late = 600;
    await someone.sign();
    // That it is stored has no page of its own: what was signed for is done, and nothing of the kernel's stands there.
    await rests(page, KERNEL);
    // Back on the page, the first step is its ticked line, and the second stands in view with the keyboard in its name.
    await page.waitFor(APP, "the first step folded", () => document.getElementById("aqua-connect")?.dataset.stands === "done" && document.querySelector("#aqua-connect .connects")?.checkVisibility() === false);
    await page.waitFor(APP, "the keyboard in the second step's form", () => document.activeElement?.closest("#aqua-crew") && document.activeElement.closest("label")?.querySelector("span")?.textContent === "Name");
    const stands = () => {
      const inView = (one) => {
        const { left, right, top, bottom } = one.getBoundingClientRect();
        const at = document.elementFromPoint((left + right) / 2, (top + bottom) / 2);
        return top >= 0 && bottom <= innerHeight && (at === one || one.contains(at));
      };
      const [first, second] = [document.getElementById("aqua-connect"), document.getElementById("aqua-crew")];
      const opens = first.querySelector("button[aria-expanded]");
      return [first.querySelector(".step-mark").textContent, inView(first.querySelector("h2")), opens.textContent, opens.getAttribute("aria-expanded"), document.activeElement.value, second.dataset.stands, inView(second.querySelector("h2")), inView(document.activeElement), inView(second.querySelector("button.send")), document.documentElement.scrollWidth <= innerWidth];
    };
    assert.deepEqual(await page.call(APP, stands), ["✓", true, "Show", "false", "OpenAI", "now", true, true, true, true], `${width} by ${height}`);
    if (pictures) await writeFile(join(pictures, `key-3-after-${width}.png`), await page.screenshot());
    // A press shows what there is to connect again, with the key that was added, and another folds it.
    await page.call(APP, () => document.querySelector("#aqua-connect button[aria-expanded]").click());
    assert.deepEqual(await page.call(APP, () => [document.querySelector("#aqua-connect .connects").checkVisibility(), document.querySelector("#aqua-connect button[aria-expanded]").textContent, [...document.querySelectorAll("#aqua-keys .row")].map((row) => [row.querySelector("strong").textContent, row.querySelector(".pill")?.textContent ?? ""])]), [true, "Hide", [["OpenAI key", "Key added"], ["OpenRouter key", ""]]], `${width} by ${height}`);
    await page.call(APP, () => document.querySelector("#aqua-connect button[aria-expanded]").click());
    assert.equal(await page.call(APP, () => document.querySelector("#aqua-connect .connects").checkVisibility()), false);
  }
  step("a key added from its row is asked for in a form that names the service and where its key goes, and then the first step is its ticked line, with the second in view and the keyboard in its name, on a wide window, a narrow one and a phone");

  // ── the role goes elsewhere: in a program's window, and as another window of theirs sees it ──
  {
    const READY = { is: "available", version: "2.1.358", account: { is: "signed_in", plan: "Max" } };
    // Tom Hagen is the Aqua. Luca uses OpenAI Codex, with a model of their own.
    const members = [{ name: "tom", title: "Tom Hagen", brain: { program: { name: "claude-code" } } }, { name: "luca", title: "Luca", brain: { program: { name: "openai-codex", model: "gpt-5.2" } } }];
    const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), bare: true, programs: [{ program: "claude-code", command: "cyfr-claude-code claude", ...READY }, { program: "openai-codex", command: "cyfr-codex codex", ...READY }], members }));
    const asks = (at) => at.call(APP, () => document.querySelector(".composer textarea")?.placeholder);
    const comes = async (at) => {
      await at.resize(1280, 900);
      await at.goto(`${home.origin}/login`);
      await at.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
      await at.call(KERNEL, click, "button", "Sign in");
      await person(at, KERNEL).sign();
      await at.waitFor(APP, "the line that names who answers", () => document.querySelector(".composer textarea")?.placeholder === "Say something to Tom Hagen");
      await at.call(APP, () => [...document.querySelectorAll(".walkthrough-box button")].find((one) => one.textContent === "Skip")?.click());
    };
    // Another window of theirs, as a phone beside a desk, stands at Today.
    const other = keep(await engine());
    await comes(other);
    await comes(page);
    // At the desk: Programs, OpenAI Codex, its sign-in once more, and then what the window asks.
    await press(".rail button", "Settings");
    await page.waitFor(APP, "the settings", () => [...document.querySelectorAll(".sections button")].some((made) => made.textContent === "Programs"));
    await press(".sections button", "Programs");
    await page.waitFor(APP, "the programs", () => [...document.querySelectorAll("#programs-list .row strong")].some((one) => one.textContent === "OpenAI Codex"));
    await page.call(APP, () => [...[...document.querySelectorAll("#programs-list .row")].find((row) => row.querySelector("strong")?.textContent === "OpenAI Codex").querySelectorAll("button")].find((one) => one.textContent === "Settings").click());
    await page.waitFor(APP, "the way to sign in again", () => [...document.querySelectorAll("#programs-list button")].some((one) => one.textContent === "Sign in again" && one.checkVisibility()));
    await page.call(APP, () => [...document.querySelectorAll("#programs-list button")].find((one) => one.textContent === "Sign in again" && one.checkVisibility()).click());
    await sees("its sign-in, with the keyboard", (now) => now?.title === "Sign in to OpenAI Codex" && now.isTyping);
    await page.type("the-code");
    await page.key("Enter");
    await sees("what the window asks", (now) => now?.asks === "Use OpenAI Codex for your Aqua?");
    const sets = () => home.heard.map((text) => JSON.parse(text)).filter(({ t, op }) => t === "call" && op === "crew.set").length;
    const before = sets();
    await press("dialog.window button", "Use it");
    // Luca uses that program, with a model of their own: Luca is made the Aqua as they are, it is said who it is, and nobody is added beside them.
    await sees("who is the Aqua by that press", (now) => now?.asks === "Luca is your Aqua from your next message.");
    assert.equal(sets(), before, "nobody was added");
    await page.key("Escape");
    await sees("the page", (now) => now === undefined);
    // No page of the Aqua was opened, and the thread names who answers all the same.
    await press(".thread-link", "Today");
    await page.waitFor(APP, "the line that names Luca", () => document.querySelector(".composer textarea")?.placeholder === "Say something to Luca");
    // The other window heard nothing of that press, and takes Tom Hagen for the Aqua still. An answer by Luca as the Aqua has it read the crew.
    assert.equal(await asks(other), "Say something to Tom Hagen");
    await other.call(APP, say, "Who is there?");
    await other.waitFor(APP, "the line that names Luca in the other window", () => document.querySelector(".composer textarea")?.placeholder === "Say something to Luca");
    assert.deepEqual(await other.call(APP, () => [...document.querySelectorAll(".said > li.theirs")].map((line) => line.getAttribute("data-by"))), ["Luca"]);
    step("a program's window makes whoever uses it the Aqua as they are and says who it is, and another window of theirs names them once they answer");
  }
});
