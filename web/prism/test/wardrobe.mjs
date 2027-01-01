// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The wardrobe in a real browser: the face of one of the crew is chosen a
// slot at a time in their own row, each choice is kept by the home at once and
// is theirs wherever they stand, and *Start over* gives the face back to the
// name.
//
//   node build.mjs && node test/wardrobe.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, until } from "./browser.mjs";
import { APP, person } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const CREW = ["scout", "scribe"];
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);

/** In the application: the wardrobe as it stands. */
const stands = () => {
  const made = document.querySelector(".wardrobe");
  if (!made) return undefined;
  const pressed = (within) => [...made.querySelectorAll(`${within} button[aria-pressed="true"]`)].map((one) => one.getAttribute("aria-label") ?? (one.textContent || one.title));
  const { right, bottom } = made.getBoundingClientRect();
  return {
    face: made.querySelector(".wardrobe-face").src,
    says: made.querySelector("[role=status]").textContent.trim(),
    open: pressed(".wardrobe-things"),
    chosen: pressed(".wardrobe-choices"),
    choices: made.querySelectorAll(".wardrobe-choices button").length,
    drawn: [...made.querySelectorAll("img")].every((one) => one.complete && one.naturalWidth > 0),
    fits: [...made.querySelectorAll("button")].every((one) => one.getBoundingClientRect().right <= right + 1) && bottom > 0,
    over: [...made.querySelectorAll(".acts button")].find((one) => one.textContent === "Start over").disabled,
  };
};
/** In the application: the face that stands in the row of `name`. */
const inRow = (name) => [...document.querySelectorAll(".row")].find((row) => row.querySelector("strong")?.textContent === name)?.querySelector("img.face")?.src;

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)), crew: CREW }));
  const page = keep(await browser());
  const { sign } = person(page, KERNEL);
  const shoot = async (name) => {
    if (!pictures) return;
    for (const scheme of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
      await new Promise((resolve) => setTimeout(resolve, 150));
      await writeFile(join(pictures, `${name}-${scheme}.png`), await page.screenshot());
    }
    await page.devtools("Emulation.setEmulatedMedia", { features: [] });
  };
  const press = async (selector, label) => assert.equal(await page.call(APP, (selector, label) => {
    const found = [...document.querySelectorAll(selector)].find((one) => (one.getAttribute("aria-label") ?? (one.textContent || one.title)) === label);
    // A press has the keyboard at what it pressed.
    found?.focus();
    found?.click();
    return Boolean(found);
  }, selector, label), true, label);
  const settled = (what, is) => until(what, async () => {
    const now = await page.call(APP, stands);
    return now?.drawn && is(now) && now;
  });

  await page.resize(1280, 860);
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".page h1")?.textContent === "Today");
  await page.call(APP, click, ".rail button", "Settings");
  await page.call(APP, click, ".sections button", "Your Aqua");
  await page.waitFor(APP, "the crew", () => document.querySelectorAll(".row img.face").length === 2);
  const byName = await until("the face by the name", () => page.call(APP, inRow, "scout"));
  // Their Aqua has its own face, and no way to another.
  assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".row button")].filter((one) => one.textContent === "Change face").map((one) => one.getAttribute("aria-label"))), ["Change the face of scout", "Change the face of scribe"]);

  await press(".row button", "Change the face of scout");
  const first = await settled("the wardrobe", ({ open }) => open.join() === "Fur");
  assert.deepEqual([first.says, first.over, first.fits, first.face === byName], ["Avatar, by their name", true, true, true], "it opens on the face the row had");
  await shoot("1-wardrobe-opens");
  step("the wardrobe opens in the row of whose face it is, on the face their name has");

  // The keyboard is at what is open, and a key that is held there, or on Shuffle, chooses nothing.
  const focused = () => page.call(APP, () => document.activeElement?.getAttribute("aria-label") ?? (document.activeElement?.textContent || document.activeElement?.title));
  assert.equal(await focused(), "Fur");
  const enter = { key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, text: "\r" };
  const hold = async () => {
    for (let times = 0; times < 12; times++) await page.devtools("Input.dispatchKeyEvent", { type: "keyDown", ...enter, autoRepeat: true });
    await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", ...enter });
  };
  await hold();
  await page.call(APP, () => [...document.querySelectorAll(".wardrobe button")].find((one) => one.textContent === "Shuffle").focus());
  await hold();
  await new Promise((resolve) => setTimeout(resolve, 300));
  const held = await page.call(APP, stands);
  assert.deepEqual([held.says, held.face === first.face, await focused()], ["Avatar, by their name", true, "Shuffle"]);
  // The control: the same key pressed once does choose, and what stood before is had again.
  await page.devtools("Input.dispatchKeyEvent", { type: "keyDown", ...enter });
  await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", ...enter });
  await settled("a face by one press", ({ says, face }) => says === "Avatar, as you chose it" && face !== first.face);
  await press(".wardrobe button", "As it was");
  await settled("the face of the name again", ({ says, face }) => says === "Avatar, by their name" && face === first.face);
  step("a key that is held chooses nothing, and one press of it does");

  // A home far away answers late. Whoever has gone on by then keeps the keyboard: in a field of the page, and at another key of the wardrobe.
  const at = (selector, label) => page.call(APP, (selector, label) => [...document.querySelectorAll(selector)].find((one) => (one.getAttribute("aria-label") ?? (one.textContent || one.title)) === label).focus(), selector, label);
  const key = async () => {
    await page.devtools("Input.dispatchKeyEvent", { type: "keyDown", ...enter });
    await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", ...enter });
  };
  const sets = () => home.heard.filter((text) => text.includes('"crew.set"')).length;
  await press(".wardrobe-things button", "Hat");
  await settled("the hats to choose", ({ open }) => open.join() === "Hat");
  home.late = 400;
  const before = sets();
  await at(".wardrobe-choices button", "Rune halo");
  await key();
  await at("input", "Find what is remembered");
  await page.type("the blue door");
  await settled("the hat a late home took", ({ chosen, says }) => chosen.join() === "Rune halo" && says === "Avatar, as you chose it");
  assert.deepEqual([await page.call(APP, () => document.activeElement.value), await focused(), sets() - before], ["the blue door", "Find what is remembered", 1], "what was typed elsewhere is all there, and chose nothing");
  await page.call(APP, () => void (document.activeElement.value = ""));
  await at(".wardrobe-choices button", "None");
  await key();
  await at(".wardrobe-things button", "Light");
  await settled("no hat", ({ chosen }) => chosen.join() === "None");
  assert.equal(await focused(), "Light");
  // The face is by the name again for what comes after.
  await at(".wardrobe button", "Start over");
  await key();
  const bare = await settled("the face of the name", ({ says }) => says === "Avatar, by their name");
  // It was opened on that face, so there is nothing to have back, and the keyboard is at what changes nothing.
  assert.deepEqual([bare.face === first.face, await focused()], [true, "Hat"]);
  home.late = 0;
  step("a late answer takes the keyboard from nobody who went on");

  await press(".wardrobe-things button", "Hat");
  const hats = await settled("the hats", ({ open }) => open.join() === "Hat");
  assert.ok(hats.choices > 10, `${hats.choices}`);
  await press(".wardrobe-choices button", "Rune halo");
  const worn = await settled("the hat worn", ({ chosen, says }) => chosen.join() === "Rune halo" && says === "Avatar, as you chose it");
  assert.notEqual(worn.face, first.face);
  assert.equal(await page.call(APP, () => document.activeElement?.title), "Rune halo", "the keyboard stays at what was chosen");
  await press(".wardrobe-tones button", "Colour: Wine");
  const toned = await settled("its colour", ({ face }) => face !== worn.face);
  await shoot("2-wardrobe-hat");
  // Whoever else of the crew stands on the page is as they were, and what was chosen is theirs in the row once they are done.
  // What stood as the wardrobe was opened is had again until it is closed.
  await press(".wardrobe button", "As it was");
  const back = await settled("the face it opened with", ({ says }) => says === "Avatar, by their name");
  assert.equal(back.face, first.face);
  await press(".wardrobe-things button", "Hat");
  await press(".wardrobe-choices button", "Rune halo");
  await settled("the hat worn again", ({ chosen, says }) => chosen.join() === "Rune halo" && says === "Avatar, as you chose it");
  await press(".wardrobe-tones button", "Colour: Wine");
  await settled("its colour again", ({ face }) => face === toned.face);
  await press(".wardrobe button", "Done");
  await until("the keyboard back at Change face", async () => (await focused()) === "Change the face of scout");
  const kept = await until("the face in the row", async () => {
    const now = await page.call(APP, inRow, "scout");
    return now && now !== byName && now;
  });
  assert.equal(await page.call(APP, () => document.querySelector(".wardrobe")), null);
  step("a part and its colour are chosen a slot at a time, kept at once, had back as it was, and are the face in the row");

  // Loaded anew, the home says what they wear: it is no other face.
  await page.goto(`${home.origin}/`);
  // Its person is on the page they were on.
  await page.waitFor(APP, "the crew again", () => document.querySelectorAll(".row img.face").length === 2);
  await until("the kept face", async () => (await page.call(APP, inRow, "scout")) === kept);
  await press(".row button", "Change the face of scout");
  await settled("the wardrobe again", ({ says }) => says === "Avatar, as you chose it");
  await press(".wardrobe button", "Shuffle");
  const chance = await settled("a face by chance", ({ face }) => face !== toned.face);
  // Enter twice on Start over: the second is on As it was, and the face that was chosen is there again.
  await at(".wardrobe button", "Start over");
  await key();
  await settled("the face given back", ({ says }) => says === "Avatar, by their name");
  assert.equal(await focused(), "As it was");
  await key();
  const again = await settled("the face it was opened with", ({ says }) => says === "Avatar, as you chose it");
  assert.deepEqual([again.face, await focused()], [toned.face, "Fur"], "the wardrobe is open still, with the keyboard at what changes nothing");
  await press(".wardrobe button", "Start over");
  const over = await settled("the face of the name", ({ says }) => says === "Avatar, by their name");
  assert.deepEqual([over.face === first.face, over.over, chance.face === first.face], [true, true, false]);
  await press(".wardrobe button", "Done");
  await until("the face by the name in the row", async () => (await page.call(APP, inRow, "scout")) === byName);
  step("the home keeps a face across a reload, Shuffle draws another, Enter twice on Start over loses no face, and Start over gives it back to the name");

  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 120_000);
