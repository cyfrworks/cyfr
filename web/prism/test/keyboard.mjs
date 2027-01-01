// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who has the keyboard once a page or a card of the kernel's closes, by real
// keys, in this machine's Chrome or the engine ENGINE names, against the stub
// home. The page comes back from a signature and its application is still on
// its way: what closes then leaves the keyboard for the application that
// comes, and what is typed once it is there is typed to it. A card comes over
// what somebody writes: however it ends, they write on where they were, and
// whoever had gone elsewhere stays there.
//
//   node build.mjs && [ENGINE=firefox|webkit] node test/keyboard.mjs [windows]

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { click, proof, until } from "./browser.mjs";
import { engine } from "./engines.mjs";
import { APP, CARD, FORM, GUARD_MS, person, shut } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const windows = process.argv[2] === "windows";
/** How long the application's files are on their way: longer than its person takes to open a page of the kernel's and close it. */
const ON_ITS_WAY_MS = 4_000;
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** In a page: counts the keys it hears from now on. */
const listens = () => {
  if (globalThis.keys === undefined) addEventListener("keydown", () => globalThis.keys++, true);
  globalThis.keys = 0;
};

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  const page = keep(await engine({ flags: ["--enable-unsafe-swiftshader"], windows }));
  const { sign } = person(page, KERNEL);
  /** Opens Security from the kernel's line and closes it again. */
  const looksAtSecurity = async () => {
    await page.call(KERNEL, click, "header button", "Security");
    await page.waitFor(KERNEL, "Security", (selector) => document.querySelector(selector)?.textContent === "Security", FORM);
    // What it reads comes while it stands, and each part that comes has it wait anew: Close is pressed until it is taken.
    await until("Security, closed", async () => {
      await page.call(KERNEL, shut, GUARD_MS).catch(() => undefined);
      return page.call(KERNEL, () => document.querySelector("dialog[open]") === null);
    });
  };
  /** Types two real keys, and says which page heard how many of them. */
  const typed = async () => {
    await page.call(KERNEL, listens);
    await page.call(APP, listens);
    await page.type("zq");
    await sleep(200);
    return { application: await page.call(APP, () => globalThis.keys), kernel: await page.call(KERNEL, () => globalThis.keys) };
  };

  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  home.slow = ON_ITS_WAY_MS;
  // Back from the signature its frame is there, and the application is not.
  await sign();
  await looksAtSecurity();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".page h1")?.textContent === "Today");
  await page.waitFor(KERNEL, "the keyboard at the application", () => document.activeElement === document.querySelector("iframe"));
  assert.deepEqual([await typed(), await page.call(APP, () => document.hasFocus())], [{ application: 2, kernel: 0 }, true]);
  step("what closes while the application is on its way leaves the keyboard for it, and what is typed once it is there is typed to it");

  await looksAtSecurity();
  assert.deepEqual([await typed(), await page.call(APP, () => document.hasFocus())], [{ application: 2, kernel: 0 }, true]);
  step("what closes over an application that is there gives it the keyboard back");

  const BOX = ".composer textarea";
  /** Where the first `selector` that is called `name`, or any, is in the page's window. */
  const spot = async (where, selector, name) => {
    const at = await page.call(where, (selector, name) => {
      const { x, y, width, height } = [...document.querySelectorAll(selector)].find((made) => made.checkVisibility() && (name === undefined || made.textContent === name)).getBoundingClientRect();
      return [x + width / 2, y + height / 2];
    }, selector, name);
    const frame = where === KERNEL ? { x: 0, y: 0 } : await page.call(KERNEL, () => (({ x, y }) => ({ x, y }))(document.querySelector("iframe").getBoundingClientRect()));
    return [at[0] + frame.x, at[1] + frame.y];
  };
  const presses = async (...on) => page.press(...(await spot(...on)));
  /** What has the keyboard in the application, by what it is called. */
  const has = () => page.call(APP, () => (document.hasFocus() ? (({ tagName, title, textContent }) => (/^(BODY|MAIN|TEXTAREA)$/.test(tagName) ? tagName : title || textContent))(document.activeElement) : "nothing"));
  /** Somebody writes "hello" in the message box, and goes back to behind "hel". */
  const writes = async () => {
    await page.call(APP, (box) => void (document.querySelector(box).value = ""), BOX);
    await presses(APP, BOX);
    await page.type("hello");
    for (let nth = 0; nth < 2; nth++) await page.key("ArrowLeft");
    assert.deepEqual(await wrote(), ["hello", 3]);
  };
  const wrote = () => page.call(APP, (box) => (({ value, selectionStart }) => [value, selectionStart])(document.querySelector(box)), BOX);
  const comes = async () => {
    void home.raise({ kind: "line", title: "Send a request?", verdicts: ["deny", "allow_once", "allow_always"] });
    await page.waitFor(KERNEL, "the card", (selector) => document.querySelector(selector)?.textContent === "Send a request?", CARD);
    await page.waitFor(KERNEL, "the card's keys", () => document.body.getAttribute("data-held") === "");
  };
  const isOver = () => page.waitFor(KERNEL, "the card closed", () => !document.querySelector("dialog.system").open);
  const ways = {
    "Deny by the pointer": () => presses(KERNEL, "dialog.system button", "Deny"),
    "Deny by Return": () => page.type("\n"),
    "Allow once by the pointer": () => presses(KERNEL, "dialog.system button", "Allow once"),
    "Later by the pointer": () => presses(KERNEL, "dialog.system button", "Later"),
    "an answer somewhere else": () => home.answers("Send a request?", "deny"),
  };
  for (const [name, ends] of Object.entries(ways)) {
    await writes();
    await comes();
    assert.deepEqual([await typed(), await has()], [{ application: 0, kernel: 2 }, "nothing"], `${name}: under the card`);
    await ends();
    await isOver();
    await page.type("XY");
    assert.deepEqual([await wrote(), await has()], [["helXYlo", 5], "TEXTAREA"], name);
    if (name.startsWith("Later")) home.answers("Send a request?", "deny");
  }
  step(`what is typed right after a card goes on where its person wrote, at the caret, and none of it reaches the application before: ${Object.keys(ways).join(", ")}`);

  await writes();
  await presses(APP, ".page h1");
  await comes();
  await presses(KERNEL, "dialog.system button", "Deny");
  await isOver();
  await page.type("XY");
  assert.deepEqual([await wrote(), await has()], [["hello", 3], "MAIN"]);
  // They went to the kernel's line, and a card came there.
  const security = () => page.call(KERNEL, () => [...document.querySelectorAll("header button")].find((made) => made.textContent === "Security").focus());
  await writes();
  await security();
  await comes();
  await presses(KERNEL, "dialog.system button", "Deny");
  await isOver();
  assert.deepEqual([await typed(), await wrote()], [{ application: 0, kernel: 2 }, ["hello", 3]]);
  step("whoever had gone beside the message box, or to the kernel's line, is not brought back to it");

  await writes();
  await security();
  await presses(APP, "summary", "New thread");
  assert.equal(await has(), "New thread");
  step("whoever comes back from the kernel's line by a press is at what they pressed");

  // By Tab off the page's end, and in again from the kernel's line: in Firefox what has the focus as the page comes to have it keeps it.
  const tabs = async (until) => {
    for (let nth = 0; nth < 12; nth++) {
      await page.key("Tab");
      if (until(await has())) return;
    }
    assert.fail("Tab leads nowhere");
  };
  await writes();
  await tabs((at) => at === "nothing");
  await security();
  await tabs((at) => at !== "nothing");
  assert.equal(await has(), "Today");
  step("whoever leaves the application by Tab comes in again at its first control");

  console.log(`\n${passed} steps passed`);
});
