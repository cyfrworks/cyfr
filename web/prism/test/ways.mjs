// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The application as it stands on a host with no bar of its own, as the CYFR
// app is: the ways to Security, to the homes and to the cards that wait are in
// its strip. The host here is the kernel over the stub home, which keeps to
// itself that it has a bar.
//
//   node build.mjs && node test/ways.mjs [folder for pictures]

import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, says } from "./browser.mjs";
import { APP, CARD, FORM, GUARD_MS, person, say, shut } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const CARD_TITLE = "Send your OpenAI key?";
const pictures = process.argv[2];
let passed = 0;
const step = (what) => console.log(`ok  ${++passed}  ${what}`);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** In the kernel, before anything of it: its first word to the application says nothing of a bar, and none is seen. */
const barless = () => {
  const { postMessage } = MessagePort.prototype;
  MessagePort.prototype.postMessage = function (message, ...more) {
    if (message?.t !== "home") return postMessage.call(this, message, ...more);
    const { bar: _bar, ...rest } = message;
    return postMessage.call(this, rest, ...more);
  };
  addEventListener("DOMContentLoaded", () => {
    const look = new CSSStyleSheet();
    look.replaceSync("body > header { display: none !important; }");
    document.adoptedStyleSheets = [...document.adoptedStyleSheets, look];
  });
};

/** The ways in the order the keyboard comes to them, each by its words, with where it stands. */
const ways = () =>
  [...document.querySelectorAll(".strip button")]
    .filter((made) => made.checkVisibility() && made.matches(".host-waits, .host-ways button"))
    .map((made) => {
      const { left, right, top, bottom } = made.getBoundingClientRect();
      const at = document.elementFromPoint((left + right) / 2, (top + bottom) / 2);
      return { says: made.textContent, seen: left >= 0 && right <= innerWidth && top >= 0 && bottom <= innerHeight && made.contains(at), cut: made.scrollWidth > made.clientWidth + 1, reached: made.tabIndex >= 0 };
    });
/** Where each of the pages' own buttons stands. */
const rail = () => [...document.querySelectorAll(".rail button")].map((made) => JSON.stringify(made.getBoundingClientRect())).join();
/** What is wider than the screen that shows it. */
const wide = () => [document.documentElement, ...document.querySelectorAll(".page, .strip, .threads, .rail, .host-ways")].filter((made) => made.checkVisibility() && made.scrollWidth > made.clientWidth + 1).map((made) => made.className || made.tagName);

const SIZES = [[1440, 900], [900, 860], [720, 640], [400, 640], [360, 640]];

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  const page = keep(await browser({ flags: ["--enable-unsafe-swiftshader"] }));
  await page.devtools("Page.addScriptToEvaluateOnNewDocument", { source: `if (top === self) (${barless})();` });
  const { sign } = person(page, KERNEL);
  const shoot = async (name) => {
    if (!pictures) return;
    for (const scheme of ["light", "dark"]) {
      await page.devtools("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: scheme }] });
      await sleep(150);
      const { data } = await page.devtools("Page.captureScreenshot", { format: "png" });
      await writeFile(join(pictures, `${name}-${scheme}.png`), Buffer.from(data, "base64"));
    }
  };
  const stands = async (what, expected) => {
    const found = await page.call(APP, ways);
    assert.deepEqual(found, expected.map((says) => ({ says, seen: true, cut: false, reached: true })), what);
    assert.deepEqual(await page.call(APP, wide), [], what);
  };

  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, () => [...document.querySelectorAll("button")].find((made) => made.textContent === "Sign in").click());
  await sign();
  await page.waitFor(APP, "today's thread", () => document.querySelector(".composer textarea") !== null && document.querySelector(".host-ways")?.hidden === false);
  for (const [width, height] of SIZES) {
    await page.resize(width, height);
    await sleep(80);
    await stands(`${width} by ${height}`, ["Security", "Your CYFRs"]);
    await shoot(`${width}x${height}`);
  }
  step("Security and Your CYFRs are in sight at each width, whole, and reached by the keyboard");

  await page.resize(1440, 900);
  await page.call(APP, click, ".host-ways button", "Security");
  await page.waitFor(KERNEL, "the host's page", says, FORM, "Security");
  await page.call(KERNEL, shut, GUARD_MS);
  step("Security opens the host's own page");

  const before = await page.call(APP, rail);
  await page.call(APP, say, "What is the weather?");
  await page.waitFor(KERNEL, "the card", says, CARD, CARD_TITLE);
  await sleep(GUARD_MS);
  await page.call(KERNEL, click, "dialog.system button", "Later");
  await page.waitFor(APP, "the card that waits", () => document.querySelector(".host-waits")?.checkVisibility());
  assert.equal(await page.call(APP, rail), before, "no page's button moves as a card comes to wait");
  for (const [width, height] of SIZES) {
    await page.resize(width, height);
    await sleep(80);
    await stands(`${width} by ${height}, with a card`, ["1 card waiting", "Security", "Your CYFRs"]);
    await shoot(`${width}x${height}-card`);
  }
  await page.resize(1440, 900);
  await page.call(APP, () => {
    const waits = document.querySelector(".host-waits");
    waits.focus();
    waits.click();
  });
  await page.waitFor(KERNEL, "the card, asked again", says, CARD, CARD_TITLE);
  await sleep(GUARD_MS + 100);
  await page.call(KERNEL, click, "dialog.system button", "Later");
  await page.waitFor(APP, "the keyboard back at what was pressed", () => document.activeElement === document.querySelector(".host-waits"));
  await page.call(APP, () => document.querySelector(".host-waits").click());
  await page.waitFor(KERNEL, "the card, once more", says, CARD, CARD_TITLE);
  await sleep(GUARD_MS + 100);
  await page.call(KERNEL, click, "dialog.system button", "Deny");
  await page.waitFor(APP, "no card waiting", () => !document.querySelector(".host-waits").checkVisibility());
  await page.waitFor(APP, "the page to have the keyboard", () => document.activeElement === document.querySelector("main.page"));
  step("a card that was set aside is counted in the strip, moves none of the pages' buttons, and is asked again from there, and the page has the keyboard once it was answered");

  // What the app draws too slowly may be quick in a browser: there is a way there, which the host asks about as about any other page.
  await page.call(APP, () => {
    const asks = globalThis.requestAnimationFrame.bind(globalThis);
    let ms = 0;
    globalThis.requestAnimationFrame = (run) => asks(() => run((ms += 120)));
    [...document.querySelectorAll(".cv-lens button")].find((made) => made.textContent === "Voxel").click();
  });
  await page.waitFor(APP, "the world as a still picture", () => document.querySelector(".cv-world-failed").checkVisibility());
  await shoot("too-slow");
  assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".cv-world-failed button")].filter((made) => made.checkVisibility()).map((made) => made.textContent)), ["Try 3D again", "Open in your browser", "Back to the board"]);
  await page.call(APP, click, ".cv-world-failed button", "Open in your browser");
  const { host: its } = new URL(home.origin);
  await page.waitFor(KERNEL, "the host's question", (host) => document.querySelector("header aside").textContent.includes(`Open ${host} in a new tab?`), its);
  await page.call(KERNEL, click, "header aside button", "Cancel");
  step("what is drawn too slowly here is opened in the person's browser from where it stands");

  assert.deepEqual(page.troubles.filter((trouble) => !/favicon\.ico|focus-without-user-activation/.test(trouble)), [], "no error of Prism's own");
  console.log(`\n${passed} steps passed`);
}, 60_000);
