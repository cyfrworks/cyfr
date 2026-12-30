// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The guard and the window's focus, in a browser whose windows are real
// ones: another window takes the focus and gives it back, and the press
// that comes back with it answers nothing, whatever in the page had the
// focus before: a card, the application's frame by its person, or that
// frame by a script of the application. A press that comes back from the
// application alone, with no window between, answers at once.
//
//   node build.mjs && node test/windows.mjs

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, says, within } from "./browser.mjs";
import { APP, CARD, GUARD_MS, person } from "./person.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const LINE = { kind: "line", verdicts: ["deny", "allow_once", "allow_always"] };
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

let home, page, sign;
const passed = [];
const step = (what) => {
  passed.push(what);
  console.log(`ok  ${what}`);
};

/** Where the middle of the first `selector` that says `text` is, in the kernel's page. */
const spot = (selector, text) =>
  page.call(KERNEL, (selector, text) => {
    const { x, y, width, height } = [...document.querySelectorAll(selector)].find((made) => made.textContent === text).getBoundingClientRect();
    return { x: x + width / 2, y: y + height / 2 };
  }, selector, text);
/** One press of the mouse at `on`, down and up. */
async function press(on) {
  for (const type of ["mousePressed", "mouseReleased"]) await page.devtools("Input.dispatchMouseEvent", { type, ...on, button: "left", clickCount: 1 });
}
/** Its person presses into the application's field, which takes the focus. */
async function works() {
  const frame = await page.call(KERNEL, () => (({ x, y }) => ({ x, y }))(document.querySelector("iframe").getBoundingClientRect()));
  const field = await page.call(APP, () => (({ x, y, width, height }) => ({ x: x + width / 2, y: y + height / 2 }))(document.querySelector("textarea").getBoundingClientRect()));
  await press({ x: frame.x + field.x, y: frame.y + field.y });
  await page.waitFor(KERNEL, "the focus in the application", () => document.activeElement?.tagName === "IFRAME");
}
/** Another window takes the focus, stays longer than any guard, and gives it back. Resolves to what closes it. */
async function another() {
  const { targetId } = await page.devtools("Target.createTarget", { url: "about:blank", newWindow: true, width: 300, height: 200 });
  await page.devtools("Target.activateTarget", { targetId });
  await page.waitFor(KERNEL, "the focus gone to another window", () => !document.hasFocus());
  assert.equal(await page.call(KERNEL, () => document.visibilityState), "visible", "the page is still seen: only the focus went");
  await sleep(GUARD_MS + 100);
  await page.devtools("Page.bringToFront");
  return () => page.devtools("Target.closeTarget", { targetId });
}
const asked = (title) => page.call(KERNEL, says, CARD, title);

async function slice() {
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);

  /** A card that is pressed at once as its window comes back, which answers nothing, and again once it has stood, which answers. `before` is what happens in the page first, and `beneath` while the card is up. */
  async function comesBack(title, before = async () => {}, beneath = async () => {}) {
    await before();
    const answered = home.raise({ title, ...LINE });
    await page.waitFor(KERNEL, "the card", says, CARD, title);
    await beneath();
    await sleep(GUARD_MS + 100);
    const on = await spot("dialog.system button", "Allow once");
    const close = await another();
    await press(on);
    await sleep(150);
    assert.equal(await asked(title), true, "the press that came back with the window's focus is not taken");
    await sleep(GUARD_MS);
    await press(on);
    assert.equal(await within(answered, "the card's answer at the home"), "allow_once");
    await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
    await close();
  }

  await comesBack("Send a request?");
  step("a card that had the focus when another window took it takes no press as its window comes back, and is answered once it has stood");

  await comesBack("Send another?", works);
  step("nor does a card that came while its person worked in the application, whose frame had the focus");

  await comesBack("Send a third?", works, async () => {
    await page.call(APP, () => (window.focus(), document.querySelector("textarea").focus()));
    await sleep(100);
  });
  step("nor one beneath which a script of the application took the focus for its frame");

  // Another window that has the focus for a few milliseconds only, between two looks of the guard.
  await page.call(KERNEL, () => void addEventListener("blur", (event) => void (event.target === window && (globalThis.left = (globalThis.left ?? 0) + 1))));
  const brief = home.raise({ title: "Send a fourth?", ...LINE });
  await page.waitFor(KERNEL, "the card", says, CARD, "Send a fourth?");
  const on = await spot("dialog.system button", "Allow once");
  let went = false;
  for (let tries = 0; tries < 8 && !went; tries++) {
    await sleep(GUARD_MS + 100);
    const before = await page.call(KERNEL, () => globalThis.left ?? 0);
    const { targetId } = await page.devtools("Target.createTarget", { url: "about:blank", newWindow: true, width: 300, height: 200 });
    await Promise.all([page.devtools("Target.activateTarget", { targetId }), page.devtools("Page.bringToFront")]);
    await press(on);
    await sleep(150);
    await page.devtools("Page.bringToFront");
    went = (await page.call(KERNEL, () => globalThis.left ?? 0)) > before;
    // A window that never took the focus shows nothing: the press was an ordinary one, and the card is asked again.
    if (!went) assert.equal(await within(brief, "the card's answer at the home"), "allow_once");
    if (!went) throw new Error("the other window never took the focus");
    await page.devtools("Target.closeTarget", { targetId });
  }
  assert.equal(await asked("Send a fourth?"), true, "a press right after a window that had the focus for a moment is not taken");
  await sleep(GUARD_MS + 100);
  await press(on);
  assert.equal(await within(brief, "the card's answer at the home"), "allow_once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  step("nor after another window had the focus for a moment only, between two looks of the guard");

  // ── the bar, from the application ──────────────────────────
  home.say({ message: { id: "b1", at: Date.now(), author: { aqua: "usr_01a09fee-045b-770b-b745-a62792bb8701" }, body: `[the docs](${home.accounts}/probe/docs)` } });
  await page.waitFor(APP, "the link", () => document.querySelector("button.link") !== null);
  const opened = () => home.probes.filter(({ url }) => url.endsWith("/probe/docs")).length;
  const stands = () => page.call(KERNEL, () => !document.querySelector("header aside").hidden);
  const asks = async () => {
    await works();
    await page.call(APP, click, "button.link", "the docs");
    await page.waitFor(KERNEL, "the bar's question", () => !document.querySelector("header aside").hidden);
    await sleep(GUARD_MS + 100);
  };
  await asks();
  await press(await spot("header aside a", "Open"));
  await page.waitFor(KERNEL, "the question answered", () => document.querySelector("header aside").hidden);
  assert.equal(await within(new Promise((resolve) => void (async () => {
    while (opened() < 1) await sleep(20);
    resolve(opened());
  })()), "the link opened"), 1);
  await page.devtools("Page.bringToFront");
  step("what the bar asks while its person works in the application is answered by their first press");

  await asks();
  const open = await spot("header aside a", "Open");
  const close = await another();
  await press(open);
  await sleep(300);
  assert.deepEqual([await stands(), opened()], [true, 1], "the press that came back with the window's focus opens nothing");
  await sleep(GUARD_MS);
  await press(await spot("header aside button", "Cancel"));
  await close();
  step("and by no press that comes back with the window's focus, after another window had it");

  console.log(`\n${passed.length} steps passed`);
}

// Its home and its browser are ended however it goes: done, failed, out of time or told to stop.
await proof(async (keep) => {
  home = keep(await stubHome({ dist: at("../dist") }));
  page = keep(await browser({ windows: true, flags: ["--disable-popup-blocking"] }));
  ({ sign } = person(page, KERNEL));
  await slice().catch((why) => {
    console.error(`\nFAILED after ${passed.length} steps`);
    console.error(page.troubles.join("\n"));
    throw why;
  });
});
