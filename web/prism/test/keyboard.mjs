// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who has the keyboard once a page of the kernel's closes, by real keys, in
// this machine's Chrome or the engine ENGINE names, against the stub home.
// The page comes back from a signature and its application is still on its
// way: what closes then leaves the keyboard for the application that comes,
// and what is typed once it is there is typed to it.
//
//   node build.mjs && [ENGINE=firefox|webkit] node test/keyboard.mjs [windows]

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { click, proof, until } from "./browser.mjs";
import { engine } from "./engines.mjs";
import { APP, FORM, GUARD_MS, person, shut } from "./person.mjs";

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

  console.log(`\n${passed} steps passed`);
});
