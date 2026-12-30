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

  // Another window that has the focus for a few milliseconds only, between two looks of the guard: the page is told of it as it happens.
  await page.call(KERNEL, () => void addEventListener("blur", (event) => void (event.target === window && (globalThis.left = (globalThis.left ?? 0) + 1))));
  const brief = home.raise({ title: "Send a fourth?", ...LINE });
  await page.waitFor(KERNEL, "the card", says, CARD, "Send a fourth?");
  const on = await spot("dialog.system button", "Allow once");
  await sleep(GUARD_MS + 100);
  const { targetId } = await page.devtools("Target.createTarget", { url: "about:blank", newWindow: true, width: 300, height: 200 });
  await Promise.all([page.devtools("Target.activateTarget", { targetId }), page.devtools("Page.bringToFront")]);
  await press(on);
  await sleep(150);
  assert.equal(await page.call(KERNEL, () => globalThis.left ?? 0), 1, "the other window took the focus from the page, once");
  assert.equal(await asked("Send a fourth?"), true, "a press right after a window that had the focus for a moment is not taken");
  await page.devtools("Target.closeTarget", { targetId });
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

  // A form with a list: Enter opens it, and comes up in the list. However the list is closed then, a press that a screen reader makes of the form's key, which no key and no pointer made, sends the form.
  await page.call(APP, click, "button", "Pair a chat");
  await page.waitFor(KERNEL, "the form with its list", () => document.querySelector("dialog.form[open] select") !== null);
  await sleep(GUARD_MS + 300);
  const key = async (key, code) => {
    const text = key === "Enter" ? { text: "\r" } : {};
    await page.devtools("Input.dispatchKeyEvent", { type: key === "Enter" ? "keyDown" : "rawKeyDown", key, code: key, windowsVirtualKeyCode: code, ...text });
    await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", key, code: key, windowsVirtualKeyCode: code });
    await sleep(120);
  };
  /** Presses the form's key as a screen reader does, and says whether the form was sent: what it says under its fields is written anew then. */
  const reads = async () => {
    await page.call(KERNEL, () => {
      document.querySelector("dialog.form .status").textContent = "untouched";
      document.querySelector("dialog.form button[type=submit]").click();
    });
    await sleep(500);
    return page.call(KERNEL, () => document.querySelector("dialog.form .status")?.textContent !== "untouched");
  };
  for (const [closed, keys] of [["Enter", [["Enter", 13], ["ArrowDown", 40], ["Enter", 13]]], ["Escape", [["Enter", 13], ["Escape", 27]]], ["Tab", [["Enter", 13], ["ArrowDown", 40], ["Tab", 9]]], ["a press beside it", [["Enter", 13]]]]) {
    await key("Shift", 16);
    await page.call(KERNEL, () => document.querySelector("dialog.form select").focus());
    for (const [name, code] of keys) await key(name, code);
    if (closed === "a press beside it") {
      await press({ x: 640, y: 420 });
      await sleep(200);
    }
    assert.equal(await reads(), true, `closed by ${closed}`);
  }
  step("a form whose list Enter opened is sent by a screen reader's press, however the list was closed");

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
