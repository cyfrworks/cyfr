// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application while its home is out of reach, in this machine's Chrome,
// against the stub home: what is sent stands over the box from the press on,
// the next is sent as well, a thread that was read stays as it was, every page
// says how the home stands, and what waited goes by itself, once and in order,
// when the home is back.
//
//   node build.mjs && node test/away.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof } from "./browser.mjs";
import { APP, person, say } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);

const ONE_WAITS = "Waiting to be sent. It sends automatically once this CYFR is back in reach.";
const ALL_WAIT = "Waiting to be sent. They send automatically, in this order, once this CYFR is back in reach.";
const AWAY = "This CYFR is out of reach. You see what was here last. If it stays that way, its computer may be off, or its address may have changed.";

/** In the application: what stands over the box, a line each, and what is in the box. */
const composer = () => ({
  waits: [...document.querySelectorAll(".unsent:not([hidden]) p, .unsent:not([hidden]) button")].map((made) => made.textContent),
  box: document.querySelector(".composer textarea").value,
  send: document.querySelector(".composer button.send").disabled,
});
/** In the application: the words of what was said in the thread that is open, in order. */
const said = () => [...document.querySelectorAll(".said > li")].map((made) => made.textContent);
/** In the application: the line over every page that says the home is out of reach, where it is seen. */
const away = () => [...document.querySelectorAll(".held-up:not(:empty)")].filter((made) => made.checkVisibility()).map((made) => made.textContent);
/** In the application: types `text` into the box, and presses nothing. */
const types = (text) => {
  const box = document.querySelector(".composer textarea");
  box.value = text;
  box.dispatchEvent(new Event("input"));
};

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: new URL("../dist", import.meta.url).pathname }));
  const page = keep(await browser());
  const { sign, answer } = person(page, KERNEL);
  const shoot = async (name) => {
    if (pictures) await writeFile(join(pictures, `${name}.png`), await page.screenshot());
  };
  /** The messages the home was asked to say, in order. */
  const sends = () => home.heard.map((text) => JSON.parse(text)).filter(({ t, op }) => t === "call" && op === "message.send");
  const hasSaid = (words) => page.waitFor(APP, `"${words}" in the thread`, (words) => [...document.querySelectorAll(".said > li")].some((made) => made.textContent.includes(words)), words);

  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".page h1")?.textContent === "Today");
  await page.call(APP, say, "Line zero");
  // The stub's Aqua asks before it answers each.
  await answer("Send your OpenAI key?", "Allow once");
  await hasSaid("You said: Line zero");
  assert.deepEqual([await page.call(APP, away), (await page.call(APP, composer)).waits], [[], []]);
  await shoot("1-in-reach");
  step("in reach a message is in the thread within a moment, and nothing says that it waits");

  home.away(true);
  await page.waitFor(APP, "the home out of reach", () => document.querySelector(".home-status").textContent === "Out of reach");
  assert.deepEqual(await page.call(APP, away), [AWAY]);
  await page.call(APP, say, "Line one");
  // From the press on: it is looked at in the same turn of the page.
  assert.deepEqual(await page.call(APP, composer), { waits: [ONE_WAITS, "Line one", "Take back"], box: "", send: true });
  await shoot("2-sent-out-of-reach");
  step("a line that is sent out of reach stands over the box at once, and says that it goes by itself");

  await page.call(APP, types, "Line two");
  assert.equal((await page.call(APP, composer)).send, false, "Send takes the next while one waits");
  await page.call(APP, say, "Line two");
  await page.call(APP, say, "Line three");
  assert.deepEqual(await page.call(APP, composer), { waits: [ALL_WAIT, "Line one", "Take back", "Line two", "Take back", "Line three", "Take back"], box: "", send: true });
  // One of them is taken back, and is written on.
  await page.call(APP, () => [...document.querySelectorAll(".unsent button")].at(-1).click());
  assert.deepEqual(await page.call(APP, composer), { waits: [ALL_WAIT, "Line one", "Take back", "Line two", "Take back"], box: "Line three", send: false });
  await page.call(APP, types, "");
  await shoot("3-the-next-is-sent-too");
  step("the next is sent while the first waits, in order, and one that waits is taken back");

  assert.equal(await page.call(APP, click, ".rail button", "Files"), true);
  await page.waitFor(APP, "the files page", () => document.querySelector(".page h1")?.textContent === "Files");
  assert.deepEqual(await page.call(APP, away), [AWAY]);
  await shoot("4-another-page");
  assert.equal(await page.call(APP, click, ".rail button", "Threads"), true);
  await page.waitFor(APP, "today's thread again", () => document.querySelector(".composer textarea") !== null && document.querySelector(".page h1")?.textContent === "Today");
  const kept = await page.call(APP, said);
  assert.deepEqual(["Line zero", "You said: Line zero"].map((words) => kept.filter((text) => text.includes(words)).length), [2, 1], "what was read of the thread is shown as it was");
  assert.deepEqual((await page.call(APP, composer)).waits, [ALL_WAIT, "Line one", "Take back", "Line two", "Take back"]);
  await shoot("5-the-thread-as-it-was");
  assert.equal(sends().length, 1, "nothing was said to the home meanwhile");
  step("every page says that the home is out of reach, and the thread that is opened again shows what was read of it and what waits");

  home.away(false);
  await hasSaid("Line two");
  for (const _ of ["Line one", "Line two"]) await answer("Send your OpenAI key?", "Allow once");
  await hasSaid("You said: Line two");
  await page.waitFor(APP, "nothing waiting any more", () => document.querySelector(".unsent").hidden && document.querySelector(".home-status").textContent !== "Out of reach");
  assert.deepEqual(sends().map(({ args }) => args.body), ["Line zero", "Line one", "Line two"]);
  assert.equal(new Set(sends().map(({ idem }) => idem)).size, 3);
  const after = (await page.call(APP, said)).join("\n");
  assert.ok(after.indexOf("Line one") < after.indexOf("Line two") && after.indexOf("Line one") > after.indexOf("Line zero"), "in the order they were sent");
  assert.deepEqual([await page.call(APP, away), (await page.call(APP, composer)).box], [[], ""]);
  assert.equal(after.includes("may or may not"), false);
  await shoot("6-back-in-reach");
  step("back in reach both go by themselves, once and in the order they were sent, and nothing says that one was not sent");

  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation|WebSocket|ERR_/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 90_000);
