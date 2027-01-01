// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Aqua as a whole in a real browser: in its bath on each page that holds
// nothing yet, clear of the words beside it and of what is pressed there, and
// over the edge of what it asks, in room of its own, and nowhere so small that
// its eyes are lost. Where somebody wants less motion it is still.
//
//   node build.mjs && node test/scenes.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { ME } from "../kernel/test/stub-roster.ts";
import { browser, click, proof } from "./browser.mjs";
import { APP, FORM, GUARD_MS, person, shut } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** In the application: how the one bath on the screen stands to the words and the buttons beside it. */
const stands = () => {
  const seen = [...document.querySelectorAll(".nothing-yet")].filter((made) => made.checkVisibility());
  const baths = seen.filter((made) => made.querySelector(".bath").checkVisibility());
  if (baths.length !== 1) return { baths: baths.length };
  const [made] = baths;
  const place = (one) => one.getBoundingClientRect();
  const frame = place(made);
  const range = document.createRange();
  const texts = [...made.querySelectorAll("strong, p")].flatMap((one) => (range.selectNodeContents(one), [...range.getClientRects()]));
  // The animal itself: what holds its hat.
  const aqua = place(made.querySelector(".bath > g"));
  const head = { left: aqua.left, right: aqua.right, top: aqua.top, bottom: Math.min(aqua.bottom, frame.bottom) };
  const buttons = [...made.querySelectorAll("button")].map(place);
  const meets = (at) => at.left < head.right && at.right > head.left && at.top < head.bottom && at.bottom > head.top;
  return {
    baths: 1,
    title: made.querySelector("strong").textContent,
    clear: [...texts, ...buttons].every((at) => !meets(at)),
    held: [...texts, ...buttons].every((at) => at.left >= frame.left && at.right <= frame.right && at.bottom <= frame.bottom),
    whole: head.top >= frame.top && head.left >= frame.left && head.right <= frame.right,
    wide: document.documentElement.scrollWidth <= innerWidth,
  };
};

/** In the application: each of Aqua's faces on the screen that is too small for its eyes. */
const small = () => [...document.querySelectorAll(".aqua-face")].filter((face) => face.checkVisibility()).map((face) => face.getBoundingClientRect()).filter(({ width, height }) => width < 24 || height < 24).map(({ width, height }) => [width, height]);

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), bare: true }));
  /** A browser in which the person of `home` came in. */
  const enters = async (options, of = home) => {
    const page = keep(await browser(options));
    await page.resize(1440, 900);
    await page.goto(`${of.origin}/login`);
    await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
    await page.call(KERNEL, click, "button", "Sign in");
    await person(page, KERNEL).sign();
    return page;
  };
  const its = await enters();
  const page = its;
  const shoot = async (name, page = its) => {
    if (!pictures) return;
    for (const scheme of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
      await sleep(320);
      const { data } = await page.devtools("Page.captureScreenshot", { format: "png" });
      await writeFile(join(pictures, `${name}-${scheme}.png`), Buffer.from(data, "base64"));
    }
  };
  const press = async (label, selector = "button") => assert.equal(await page.call(APP, click, selector, label), true, label);
  const SIZES = [["wide", 1440, 900], ["laptop", 1024, 700], ["hand", 390, 780]];
  /** The page that is open says `title` beside the bath, at each size. */
  const isBare = async (name, title) => {
    await page.waitFor(APP, title, (title) => [...document.querySelectorAll(".nothing-yet strong")].some((made) => made.textContent === title && made.checkVisibility()), title);
    for (const [size, width, height] of SIZES) {
      await page.resize(width, height);
      await sleep(80);
      assert.deepEqual(await page.call(APP, stands), { baths: 1, title, clear: true, held: true, whole: true, wide: true }, `${name}, ${size}`);
      assert.deepEqual(await page.call(APP, small), [], `${name}, ${size}`);
      await shoot(`${name}-${size}`);
    }
    await page.resize(1440, 900);
  };

  // A thread with nothing on its canvas has the whole width, and its head the way to an empty one.
  await page.waitFor(APP, "the way to an empty canvas", () => document.querySelector(".canvas-way")?.checkVisibility() === true && document.querySelector(".board")?.checkVisibility() === false);
  await page.call(APP, click, ".thread-head button", "Canvas");
  await page.waitFor(APP, "the canvas with nothing on it", () => document.querySelector(".cv-bare")?.checkVisibility() === true);
  const canvas = await page.call(APP, stands);
  assert.deepEqual(canvas, { baths: 1, title: "Nothing on the canvas yet", clear: true, held: true, whole: true, wide: true });
  assert.equal(await page.call(APP, () => {
    const { x, y, width, height } = document.querySelector(".cv-bare .nothing-yet").getBoundingClientRect();
    return document.elementFromPoint(x + width / 2, y + height / 2).closest(".cv-stage") !== null;
  }), true, "a press goes through it, to the board");
  await shoot("canvas-wide");
  step("a canvas with nothing on it has a name and the bath, with the messages beside it in words alone, and the board beneath it is moved all the same");

  for (const [rail, title] of [["Files", "No files yet"]]) {
    await press(rail, ".rail button");
    await isBare(rail.toLowerCase(), title);
  }
  await press("Settings", ".rail button");
  for (const [section, title] of [["Credentials", "No credentials yet"], ["Shares", "Nothing shared yet"], ["Chats", "No chats yet"], ["Tool servers", "No tool servers yet"], ["Usage", "Nothing used in the last 30 days"]]) {
    await page.waitFor(APP, "the settings", () => document.querySelectorAll(".sections button").length > 10);
    await press(section, ".sections button");
    await isBare(section.toLowerCase().replace(" ", "-"), title);
  }
  // While a list is read nobody knows yet where its button will stand: there is none to press.
  await press("Credentials", ".sections button");
  await page.waitFor(APP, "the credentials", () => document.querySelector(".nothing-yet") !== null);
  const pressable = () => [...document.querySelectorAll(".sheet button")].filter((made) => made.textContent === "Add a credential" && made.checkVisibility({ visibilityProperty: true })).length;
  assert.equal(await page.call(APP, pressable), 1);
  assert.equal(await page.call(APP, () => {
    const rows = document.querySelector(".sheet .rows");
    const loading = document.createElement("p");
    loading.className = "loading";
    rows.replaceChildren(loading);
    return [...document.querySelectorAll(".sheet button")].filter((made) => made.textContent === "Add a credential" && made.checkVisibility({ visibilityProperty: true })).length;
  }), 0);
  assert.equal(await page.call(APP, () => {
    document.querySelector(".sheet .rows").replaceChildren();
    return document.querySelector(".page-actions button.primary").checkVisibility({ visibilityProperty: true });
  }), true, "where there is any, the page has its button at the top");
  step("each page that holds nothing yet has one bath, whole and clear of the words and of what is pressed there, on a wide screen, a small laptop and in a hand");

  // A press takes the keyboard to what is pressed.
  await page.call(APP, () => document.querySelector(".sections button").focus());
  await press("Security", ".sections button:first-child");
  await page.waitFor(KERNEL, "the host's page", (selector) => document.querySelector(selector)?.textContent === "Security", FORM);
  assert.equal(await page.call(APP, () => [...document.querySelectorAll(".sections button")].every((made) => made.querySelector("svg")?.getBoundingClientRect().width > 0)), true);
  await page.call(KERNEL, shut, GUARD_MS);
  await page.waitFor(APP, "the keyboard back at what was pressed", () => document.hasFocus() && document.activeElement.textContent === "Security");
  await page.resize(1024, 700);
  assert.deepEqual(await page.call(APP, () => {
    const [nav, last] = [".settings-nav", ".section-group:last-child button:last-child"].map((one) => document.querySelector(one));
    return [last.textContent, last.getBoundingClientRect().bottom <= innerHeight, nav.scrollHeight <= nav.clientHeight];
  }), ["People", true, true], "the last of them on a small laptop");
  await page.resize(1440, 900);
  step("Security is the first of the settings and opens the host's own page, and each has its picture");

  await press("Threads", ".rail button");
  await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null);
  home.say({ message: { at: Date.now(), author: { aqua: ME }, body: "I can write the report now. One thing first.", id: "msg_1" } });
  home.say({ tile: { tile_kind: "question", title: "Which month should the report start with?", asks: "one", choices: ["October", "November"] } });
  await page.waitFor(APP, "Aqua over what it asks", () => document.querySelector(".said > li.tile > .peek")?.checkVisibility() === true);
  await sleep(400);
  const peeks = () => {
    const [peek, tile] = [".said > li.tile > .peek", ".said > li.tile"].map((one) => document.querySelector(one).getBoundingClientRect());
    const at = (label) => [...document.querySelectorAll(".said > li.tile button")].find((made) => made.textContent === label).getBoundingClientRect();
    const before = document.querySelector(".said > li.tile").previousElementSibling.getBoundingClientRect();
    return { on: Math.abs(peek.bottom - tile.top) <= 1.5, clear: peek.top + 4 - before.bottom >= 16, beside: Math.abs(at("Dismiss").top - at("Answer").top) < 1, within: peek.left >= tile.left && peek.right <= tile.right };
  };
  for (const [size, width, height] of SIZES) {
    await page.resize(width, height);
    await sleep(100);
    assert.deepEqual(await page.call(APP, peeks), { on: true, clear: true, beside: true, within: true }, size);
    assert.deepEqual(await page.call(APP, small), [], size);
    await shoot(`question-${size}`);
  }
  await page.resize(1440, 900);
  const moves = () => [...document.querySelectorAll(".peek > g, .bath, .bath *")].map((made) => getComputedStyle(made).animationName).filter((name) => name !== "none");
  assert.deepEqual(await page.call(APP, moves), [], "it has come up, and nothing else moves");
  // Each thing that comes draws the thread: the head that is there stays as it is, and another that comes does so once.
  await page.call(APP, () => {
    globalThis.came = 0;
    document.addEventListener("animationstart", ({ animationName }) => void (globalThis.came += animationName === "peeks" ? 1 : 0));
  });
  for (let nth = 0; nth < 5; nth++) home.say({ message: { at: Date.now(), author: { aqua: ME }, body: `And another thing, ${nth}.`, id: `msg_more${nth}` } });
  await page.waitFor(APP, "what was said since", () => document.querySelectorAll(".said > li").length === 7);
  await sleep(400);
  assert.equal(await page.call(APP, () => globalThis.came), 0);
  home.say({ tile: { tile_kind: "question", title: "And which one should it end with?", asks: "one", choices: ["March", "April"] } });
  await page.waitFor(APP, "Aqua over the second question", () => document.querySelectorAll(".said > li.tile > .peek").length === 2);
  await sleep(400);
  home.say({ message: { at: Date.now(), author: { aqua: ME }, body: "Take your time.", id: "msg_last" } });
  await page.waitFor(APP, "the last that was said", () => document.querySelectorAll(".said > li").length === 9);
  await sleep(400);
  assert.equal(await page.call(APP, () => globalThis.came), 1);
  const still = await enters({ flags: ["--force-prefers-reduced-motion"] });
  await still.waitFor(APP, "Aqua over what it asks", () => document.querySelector(".said > li.tile > .peek")?.checkVisibility() === true);
  assert.deepEqual(await still.call(APP, moves), []);
  await page.call(APP, () => document.querySelectorAll(".said li.tile .tile-choice input")[1].click());
  await press("Answer", ".said li.tile button");
  await page.waitFor(APP, "what was answered", () => document.querySelector(".said li.tile .tile-answer") !== null && [...document.querySelectorAll(".said > li.tile")].map((made) => made.querySelector(".peek") !== null).join() === "false,true");
  step("Aqua looks over the edge of what it asks, in room of its own, is still for whoever wants that, and is gone once it is answered");

  const begun = await enters(undefined, keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), unused: true })));
  await begun.waitFor(APP, "the welcome", () => document.querySelector(".welcome")?.checkVisibility() === true);
  const greets = () => {
    const [made, log] = [".welcome", ".message-log"].map((one) => document.querySelector(one));
    const [{ top, bottom, left, right }, around] = [made, log].map((one) => one.getBoundingClientRect());
    return { buttons: [...document.querySelectorAll(".thread button")].filter((one) => one.checkVisibility() && /key|credential|chat|Aqua/.test(one.textContent)).map((one) => one.textContent), whole: top >= around.top && bottom <= around.bottom && left >= around.left && right <= around.right, still: made.parentElement.scrollHeight <= made.parentElement.clientHeight };
  };
  for (const [size, width, height] of SIZES) {
    await begun.resize(width, height);
    await sleep(100);
    assert.deepEqual(await begun.call(APP, greets), { buttons: ["Add a credential", "Open Your Aqua"], whole: true, still: true }, size);
    assert.deepEqual(await begun.call(APP, small), [], size);
    await shoot(`welcome-${size}`, begun);
  }
  step("whoever sets a CYFR up is welcomed with one thing to do first, whole at each size");
});
