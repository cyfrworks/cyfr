// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// The guard and the window's focus, in a browser whose windows are real
// ones: another window takes the focus and gives it back, and the press
// that comes back with it answers nothing, whatever in the page had the
// focus before: a card, the application's frame by its person, or that
// frame by a script of the application. A press that comes back from the
// application alone, with no window between, answers at once. A page that
// is in front again reads what was changed in the other window meanwhile.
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

let home, page, sign, free;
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
/** Another window takes the focus and stays longer than any guard. Resolves to what closes it. */
async function another() {
  const { targetId } = await page.devtools("Target.createTarget", { url: "about:blank", newWindow: true, width: 300, height: 200 });
  await page.devtools("Target.activateTarget", { targetId });
  await page.waitFor(KERNEL, "the focus gone to another window", () => !document.hasFocus());
  assert.equal(await page.call(KERNEL, () => document.visibilityState), "visible", "the page is still seen: only the focus went");
  await sleep(GUARD_MS + 100);
  return () => page.devtools("Target.closeTarget", { targetId });
}
/** The page's window comes back and is pressed at `on` in the same breath: the browser is asked for both at once, so that no wait of the proof's own stands between the window and the press, however busy the machine is. Whichever of the two the page hears of first, the press answers nothing. */
const comesWith = (on) => Promise.all([page.devtools("Page.bringToFront"), press(on)]);
const asked = (title) => page.call(KERNEL, says, CARD, title);

async function enters() {
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  await page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);
}

async function slice() {
  await enters();

  /** A card that is pressed at once as its window comes back, which answers nothing, and again once it has stood, which answers. `before` is what happens in the page first, and `beneath` while the card is up. */
  async function comesBack(title, before = async () => {}, beneath = async () => {}) {
    await before();
    const answered = home.raise({ title, ...LINE });
    await page.waitFor(KERNEL, "the card", says, CARD, title);
    await beneath();
    await free("dialog.system button", "Allow once");
    const on = await spot("dialog.system button", "Allow once");
    const close = await another();
    await comesWith(on);
    await sleep(150);
    assert.equal(await asked(title), true, "the press that came back with the window's focus isn’t taken");
    await free("dialog.system button", "Allow once");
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
  // The page keeps, by its own clock, when its window lost the focus or got it back, and when a press went down. Its frame taking the focus is told in the same way, as a card that was answered gives it back: only where the window lost it was it another window.
  await page.call(KERNEL, () => {
    globalThis.heard = { left: 0, changed: 0, down: 0 };
    addEventListener("blur", (event) => void (event.target === window && !document.hasFocus() && (heard.left++, (heard.changed = performance.now()))));
    addEventListener("focus", (event) => void (event.target === window && (heard.changed = performance.now())));
    addEventListener("pointerdown", () => void (heard.down = performance.now()), true);
  });
  /**
   * A card, another window for a moment, and a press. Whether the press says anything of the guard is the page's to
   * say: it does where it went down after the page heard of the other window, once, and well within the guard's time
   * of that. On a busy machine it may go down later, and is then rightly taken: that card is answered, and the same is
   * asked of the next.
   */
  let brief, on, targetId;
  for (let tries = 1; ; tries++) {
    assert.ok(tries <= 6, "no press went down within the guard's time of the other window, in six cards");
    const title = tries === 1 ? "Send a fourth?" : `Send a fourth? (${tries})`;
    brief = home.raise({ title, ...LINE });
    await page.waitFor(KERNEL, "the card", says, CARD, title);
    await free("dialog.system button", "Allow once");
    on = await spot("dialog.system button", "Allow once");
    await page.call(KERNEL, () => void Object.assign(heard, { left: 0, changed: 0, down: 0 }));
    ({ targetId } = await page.devtools("Target.createTarget", { url: "about:blank", newWindow: true, width: 300, height: 200 }));
    await Promise.all([page.devtools("Target.activateTarget", { targetId }), page.devtools("Page.bringToFront")]);
    // A browser says that it moved the focus before the page has heard of it: the press that is asked about is one after that.
    await page.waitFor(KERNEL, "the page told that its window lost the focus", () => heard.left > 0);
    await press(on);
    await sleep(150);
    const { left, after } = await page.call(KERNEL, () => ({ left: heard.left, after: heard.down - heard.changed }));
    const taken = !(await asked(title));
    // Whenever the press came: the other window was no doing of the application's. It is not taken down for it, and a card that is still asked stands where it stood.
    assert.equal(await page.call(KERNEL, () => document.querySelectorAll("iframe").length), 1, `the application stays, with the press ${Math.round(after)} ms after the other window`);
    if (!taken) assert.deepEqual(await spot("dialog.system button", "Allow once"), on, "the card doesn’t move");
    if (left === 1 && after >= 0 && after < GUARD_MS - 100) {
      assert.equal(taken, false, `a press ${Math.round(after)} ms after a window that had the focus for a moment isn’t taken`);
      break;
    }
    // It says nothing of the guard. The card is answered, by that press or by one more once it has stood.
    await page.devtools("Target.closeTarget", { targetId });
    if (!taken) {
      await free("dialog.system button", "Allow once");
      await press(await spot("dialog.system button", "Allow once"));
    }
    assert.equal(await within(brief, "the card's answer at the home"), "allow_once");
    await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  }
  await page.devtools("Target.closeTarget", { targetId });
  await free("dialog.system button", "Allow once");
  // The other window was no doing of the application's: it is not taken down for it, and the card stands where it stood.
  assert.deepEqual([await page.call(KERNEL, () => document.querySelectorAll("iframe").length), await spot("dialog.system button", "Allow once")], [1, on], "the application stays, and the card doesn’t move");
  await press(on);
  assert.equal(await within(brief, "the card's answer at the home"), "allow_once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  step("nor after another window had the focus for a moment only, between two looks of the guard");

  // A form of the kernel's that is opened from another one, whose key had the focus and went with it: the form has the focus, and another window for a moment takes the application down no more than under a card.
  await page.call(KERNEL, click, "header button", "Security");
  await page.waitFor(KERNEL, "the page for what may act", () => document.querySelector("dialog.form[open] h2")?.textContent === "Security");
  // It stands at the end of the page, which is longer than its window.
  await page.call(KERNEL, () => [...document.querySelectorAll("dialog.form button")].find((made) => made.textContent === "Invite someone").scrollIntoView({ block: "center" }));
  await free("dialog.form button", "Invite someone");
  await press(await spot("dialog.form button", "Invite someone"));
  await page.waitFor(KERNEL, "the form for an invitation", () => document.querySelector("dialog.form[open] h2")?.textContent === "Invite someone");
  assert.equal(await page.call(KERNEL, () => document.activeElement === document.querySelector("dialog.form input")), true, "the form's field has the focus");
  await page.call(KERNEL, () => void Object.assign(heard, { left: 0, changed: 0, down: 0 }));
  const { targetId: other } = await page.devtools("Target.createTarget", { url: "about:blank", newWindow: true, width: 300, height: 200 });
  await Promise.all([page.devtools("Target.activateTarget", { targetId: other }), page.devtools("Page.bringToFront")]);
  await page.waitFor(KERNEL, "the page told that its window lost the focus", () => heard.left > 0);
  await page.waitFor(KERNEL, "the window back", () => document.hasFocus());
  await sleep(200);
  assert.deepEqual(await page.call(KERNEL, () => [document.querySelectorAll("iframe").length, document.querySelector("dialog.form .notice").hidden]), [1, true], "the application stays under the form");
  // The field is disabled, as the kernel disables it while what was typed is sent. The dialog has the focus in that step, before the browser would leave it with the page, and the other window for a moment takes nothing down then either.
  const lent = await page.call(KERNEL, async () => {
    document.querySelector("dialog.form input").disabled = true;
    await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    return document.activeElement === document.querySelector("dialog.form");
  });
  assert.equal(lent, true, "the dialog has the focus while its field can’t");
  await page.call(KERNEL, () => void Object.assign(heard, { left: 0, changed: 0, down: 0 }));
  await Promise.all([page.devtools("Target.activateTarget", { targetId: other }), page.devtools("Page.bringToFront")]);
  await page.waitFor(KERNEL, "the page told once more that its window lost the focus", () => heard.left > 0);
  await page.waitFor(KERNEL, "the window back once more", () => document.hasFocus());
  await sleep(200);
  assert.deepEqual(await page.call(KERNEL, () => [document.querySelectorAll("iframe").length, document.querySelector("dialog.form .notice").hidden]), [1, true], "the application stays under a form whose field was disabled");
  const given = await page.call(KERNEL, async () => {
    document.querySelector("dialog.form input").disabled = false;
    await new Promise((resolve) => requestAnimationFrame(resolve));
    return document.activeElement === document.querySelector("dialog.form input");
  });
  assert.equal(given, true, "the field has the focus again once it can");
  await page.devtools("Target.closeTarget", { targetId: other });
  await free("dialog.form button", "Cancel");
  await press(await spot("dialog.form button", "Cancel"));
  await page.waitFor(KERNEL, "the form closed", () => !document.querySelector("dialog.form").open);
  step("nor is the application taken down under a form that was opened from another, for a window that had the focus for a moment");

  // ── the bar, from the application ──────────────────────────
  home.say({ message: { id: "b1", at: Date.now(), author: { aqua: "usr_01a09fee-045b-770b-b745-a62792bb8701" }, body: `[the docs](${home.accounts}/probe/docs)` } });
  await page.waitFor(APP, "the link", () => document.querySelector("button.link") !== null);
  const opened = () => home.probes.filter(({ url }) => url.endsWith("/probe/docs")).length;
  const stands = () => page.call(KERNEL, () => !document.querySelector("header aside").hidden);
  const asks = async () => {
    await works();
    await page.call(APP, click, "button.link", "the docs");
    await page.waitFor(KERNEL, "the bar's question", () => !document.querySelector("header aside").hidden);
    await free("header aside a", "Open");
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
  await comesWith(open);
  await sleep(300);
  assert.deepEqual([await stands(), opened()], [true, 1], "the press that came back with the window's focus opens nothing");
  await free("header aside button", "Cancel");
  await press(await spot("header aside button", "Cancel"));
  await close();
  step("and by no press that comes back with the window's focus, after another window had it");

  // A form with a list: Enter opens it, and comes up in the list. However the list is closed then, a press that a screen reader makes of the form's key, which no key and no pointer made, sends the form.
  await page.call(APP, click, "button", "Connect a chat");
  await page.waitFor(KERNEL, "the form with its list", () => document.querySelector("dialog.form[open] select") !== null);
  await free();
  const key = async (key, code) => {
    const text = key === "Enter" ? { text: "\r" } : {};
    await page.devtools("Input.dispatchKeyEvent", { type: key === "Enter" ? "keyDown" : "rawKeyDown", key, code: key, windowsVirtualKeyCode: code, ...text });
    await page.devtools("Input.dispatchKeyEvent", { type: "keyUp", key, code: key, windowsVirtualKeyCode: code });
    await sleep(120);
  };
  /** Presses the form's key as a screen reader does, and says whether the form was sent: what it says under its fields is written anew then. Which app the list was left on is for the pointer to say that rests over it, so the form is sent for one that asks for nothing to be filled in. */
  const reads = async () => {
    await page.call(KERNEL, () => {
      const app = document.querySelector("dialog.form select");
      app.value = "telegram";
      app.dispatchEvent(new Event("change"));
    });
    // What an app asks for stands above the key and moves it, which has all wait anew.
    await free();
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
}

/** A program is removed in another window while this one is behind it, with its person at the application. */
async function behind() {
  const PROGRAM = { program: "claude-code", way: "brain", command: "cyfr-claude-code claude", folder: { kept: { megabytes: 5120 } } };
  /** Until the first key in the row of the program says `label`. */
  const offers = (label, what) =>
    page.waitFor(APP, what, (label) => [...document.querySelectorAll(".row")].find((row) => row.querySelector("strong")?.textContent === "Claude Code")?.querySelector("button")?.textContent === label, label);
  await enters();
  await page.call(APP, click, ".rail button", "Settings");
  for (const where of ["Your Aqua", "Programs"]) {
    const { revision } = (await home.programs.answers("program.create", PROGRAM)).ok.created;
    await page.call(APP, click, ".sections button", where);
    await offers("Install", `the program, in ${where}`);
    await page.waitFor(KERNEL, "the keyboard at the application", () => document.activeElement?.tagName === "IFRAME");
    const close = await another();
    await home.programs.answers("program.delete", { program: PROGRAM.program, seen: revision });
    await close();
    await page.devtools("Page.bringToFront");
    await offers("Set up", `the program gone from ${where}`);
  }
  step("a page that is in front again shows no program that was removed in another window meanwhile");
}

// Its home and its browser are ended however it goes: done, failed, out of time or told to stop.
await proof(async (keep) => {
  home = keep(await stubHome({ dist: at("../dist") }));
  page = keep(await browser({ windows: true, flags: ["--disable-popup-blocking"] }));
  ({ sign, free } = person(page, KERNEL));
  const runs = async () => {
    await slice();
    home = keep(await stubHome({ dist: at("../dist"), bare: true, programs: [] }));
    await behind();
    console.log(`\n${passed.length} steps passed`);
  };
  await runs().catch((why) => {
    console.error(`\nFAILED after ${passed.length} steps`);
    console.error(page.troubles.join("\n"));
    throw why;
  });
});
