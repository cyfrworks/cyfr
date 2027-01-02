// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who has the keyboard once a page or a card of the kernel's closes, by real
// keys, in this machine's Chrome or the engine ENGINE names, against the stub
// home. The page comes back from a signature and its application is still on
// its way: what closes then leaves the keyboard for the application that
// comes, and what is typed once it is there is typed to it. A card comes over
// what somebody writes: however it ends, they write on where they were, and
// whoever had gone elsewhere stays there. Nobody is held in the application:
// Tab leads from it to the kernel's line and back. Chrome's windows are real
// ones, of which another takes the focus for a while: those of the other two
// never take it from each other here.
//
//   node build.mjs && [ENGINE=firefox|webkit] node test/keyboard.mjs

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { click, proof, until } from "./browser.mjs";
import { ENGINE, engine } from "./engines.mjs";
import { APP, CARD, FORM, person, shut } from "./person.mjs";

const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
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
  const page = keep(await engine({ flags: ["--enable-unsafe-swiftshader"], windows: true }));
  const { sign, free } = person(page, KERNEL);
  /** Opens Security from the kernel's line and closes it again. */
  const looksAtSecurity = async () => {
    await page.call(KERNEL, click, "header button", "Security");
    await page.waitFor(KERNEL, "Security", (selector) => document.querySelector(selector)?.textContent === "Security", FORM);
    // What it reads comes while it stands, and each part that comes has it wait anew: Close is pressed until it is taken.
    await until("Security, closed", async () => {
      await page.call(KERNEL, shut).catch(() => undefined);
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
  const spot = async (where, selector, name = "") => {
    const at = await page.call(where, (selector, name) => {
      const { x, y, width, height } = [...document.querySelectorAll(selector)].find((made) => made.checkVisibility() && (name === "" || made.textContent === name)).getBoundingClientRect();
      return [x + width / 2, y + height / 2];
    }, selector, name);
    const frame = where === KERNEL ? { x: 0, y: 0 } : await page.call(KERNEL, () => (({ x, y }) => ({ x, y }))(document.querySelector("iframe").getBoundingClientRect()));
    return [at[0] + frame.x, at[1] + frame.y];
  };
  const presses = async (...on) => page.press(...(await spot(...on)));
  /** What has the keyboard in the application, by what it is called. */
  const has = () => page.call(APP, () => (document.hasFocus() ? (({ tagName, title, textContent }) => (/^(BODY|MAIN|TEXTAREA)$/.test(tagName) ? tagName : title || textContent))(document.activeElement) : "nothing"));
  /** Waits until `what` of the application has the keyboard, without a press: a browser takes a moment to hand it to the frame. */
  const gets = (what, when) => until(`${what} at the keyboard, ${when}`, async () => (await has()) === what);
  /** Somebody writes "hello" in the message box, and goes back to behind "hel". The page is told that the box was emptied: it keeps what is being written, and puts it back as it draws. */
  const writes = async () => {
    await page.call(APP, (selector) => {
      const box = document.querySelector(selector);
      box.value = "";
      box.dispatchEvent(new Event("input", { bubbles: true }));
    }, BOX);
    await presses(APP, BOX);
    await page.type("hello");
    for (let nth = 0; nth < 2; nth++) await page.key("ArrowLeft");
    assert.deepEqual(await wrote(), ["hello", 3]);
  };
  const wrote = () => page.call(APP, (box) => (({ value, selectionStart }) => [value, selectionStart])(document.querySelector(box)), BOX);
  const shows = async () => {
    void home.raise({ kind: "line", title: "Send a request?", verdicts: ["deny", "allow_once", "allow_always"] });
    await page.waitFor(KERNEL, "the card", (selector) => document.querySelector(selector)?.textContent === "Send a request?", CARD);
  };
  const comes = async () => {
    await shows();
    await free("dialog.system button", "Allow once");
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
    await gets("TEXTAREA", name);
    await page.type("XY");
    assert.deepEqual([await wrote(), await has()], [["helXYlo", 5], "TEXTAREA"], name);
    if (name.startsWith("Later")) home.answers("Send a request?", "deny");
  }
  step(`what is typed once a card is over goes on where its person wrote, at the caret, and none of it reaches the application before: ${Object.keys(ways).join(", ")}`);

  /** Closes the page of the kernel's that is open by what `shuts` it, which is done until it is taken: what it reads comes while it stands, and has it wait anew. */
  const closes = (shuts) => until("the page closed", async () => {
    await free();
    if (await page.call(KERNEL, () => document.querySelector("dialog.form").open)) await shuts();
    return page.call(KERNEL, () => !document.querySelector("dialog.form").open);
  });
  const opened = () => page.waitFor(KERNEL, "Security", (selector) => document.querySelector(selector)?.textContent === "Security", FORM);
  const shutting = { "by the pointer": () => presses(KERNEL, "dialog.form button", "Close"), "by Escape": () => page.key("Escape") };
  for (const [name, shuts] of Object.entries(shutting)) {
    await writes();
    await presses(KERNEL, "header button", "Security");
    await opened();
    assert.deepEqual([await typed(), await has()], [{ application: 0, kernel: 2 }, "nothing"], "under Security");
    await closes(shuts);
    await gets("TEXTAREA", `Security, closed ${name}`);
    await page.type("XY");
    assert.deepEqual([await wrote(), await has()], [["helXYlo", 5], "TEXTAREA"], `Security, closed ${name}`);
  }
  // Whoever went to its key by the keyboard is back at that.
  const security = () => page.call(KERNEL, () => [...document.querySelectorAll("header button")].find((made) => made.textContent === "Security").focus());
  await writes();
  await security();
  await page.type("\n");
  await opened();
  await closes(shutting["by Escape"]);
  assert.deepEqual([await page.call(KERNEL, () => document.activeElement.textContent), await wrote()], ["Security", ["hello", 3]]);
  step(`so it does after a page of the kernel's own, closed ${Object.keys(shutting).join(" and ")}, and whoever came to that by the keyboard is at its key again`);

  // The kernel's line asks, and is answered by a key. In Firefox no frame is given the focus while a key is being handled.
  home.say({ message: { id: "k1", at: Date.now(), author: { aqua: "usr_01a09fee-045b-770b-b745-a62792bb8701" }, body: `[the docs](${home.accounts}/probe/docs)` } });
  await page.waitFor(APP, "the link", () => [...document.querySelectorAll("button.link")].some((made) => made.textContent === "the docs"));
  for (const key of ["Escape", "\n"]) {
    // The page moves as the question comes and goes: what was pressed beside the link is pressed again.
    await until("the line's question", async () => {
      await presses(APP, "button.link", "the docs");
      await sleep(100);
      return page.call(KERNEL, () => !document.querySelector("header aside").hidden);
    });
    await (key === "Escape" ? page.key(key) : page.type(key));
    await page.waitFor(KERNEL, "the question answered", () => document.querySelector("header aside").hidden);
    await until("the keyboard at what was pressed", () => page.call(APP, () => document.hasFocus() && document.activeElement.matches("button.link")));
  }
  step("what the kernel's line asked and was answered by a key gives the keyboard back to what was pressed");

  // They pressed beside the box, on the page, and beside the page, where nothing has the keyboard by that.
  for (const [beside, left] of [[".page h1", "MAIN"], [".home-name", "BODY"]]) {
    await writes();
    await presses(APP, beside);
    await comes();
    await presses(KERNEL, "dialog.system button", "Deny");
    await isOver();
    await gets(left, `as they had pressed ${beside}`);
    await page.type("XY");
    assert.deepEqual([await wrote(), await has()], [["hello", 3], left]);
  }
  // They went to the kernel's line, and a card came there.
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

  /** What has the keyboard, in the kernel's line or in the application. */
  const at = async () => ((await has()) === "nothing" ? page.call(KERNEL, () => document.activeElement.textContent) : has());
  /** By Tab backwards from the message box to the last key of the kernel's line and the one before, and forwards again to the application's first. */
  const goesRound = async (when) => {
    await gets("TEXTAREA", when);
    for (let nth = 0; nth < 20 && (await has()) !== "nothing"; nth++) await page.key("Shift+Tab");
    const went = [await at()];
    for (const key of ["Shift+Tab", "Tab", "Tab"]) {
      await page.key(key);
      went.push(await at());
    }
    assert.deepEqual(went, ["Sign out", "Security", "Sign out", "Today"], when);
  };
  await writes();
  await goesRound("as they write");
  await writes();
  await comes();
  await presses(KERNEL, "dialog.system button", "Deny");
  await isOver();
  await goesRound("after a card");
  if (ENGINE === "chromium") {
    /** Another window has the focus for a while, and `meanwhile` something happens here. */
    const away = async (meanwhile = async () => {}) => {
      const { targetId } = await page.devtools("Target.createTarget", { url: "about:blank", newWindow: true, width: 300, height: 200 });
      await page.devtools("Target.activateTarget", { targetId });
      await page.waitFor(KERNEL, "the focus gone to another window", () => !document.hasFocus());
      await meanwhile();
      await page.devtools("Target.closeTarget", { targetId });
      await page.devtools("Page.bringToFront");
      await page.waitFor(KERNEL, "the focus back in the window", () => document.hasFocus());
    };
    await writes();
    await away();
    await gets("TEXTAREA", "after the window was away");
    await page.type("XY");
    assert.deepEqual(await wrote(), ["helXYlo", 5]);
    await goesRound("after the window was away");
    await security();
    await away();
    assert.equal(await at(), "Security");
    // A card that came while they were away is the first they see.
    await writes();
    await away(() => shows());
    await free("dialog.system button", "Allow once");
    await presses(KERNEL, "dialog.system button", "Deny");
    await gets("TEXTAREA", "after a card that came meanwhile");
    await page.type("XY");
    assert.deepEqual(await wrote(), ["helXYlo", 5]);
  }
  step(`Tab leads from the application to each key of the kernel's line and back, also after a card${ENGINE === "chromium" ? " and after another window" : ""}`);

  // ── the switches beside the message ────────────────────────
  // A thread to share, begun as its person does. There what is written goes to everyone, unless the tick beside the message has it go to one's own Aqua alone.
  await presses(APP, "summary", "New thread");
  await page.call(APP, () => {
    const [kind, title] = [document.querySelector('.new-thread select[aria-label="What kind of thread"]'), document.querySelector('.new-thread input[aria-label="Title"]')];
    kind.value = "shared";
    kind.dispatchEvent(new Event("change", { bubbles: true }));
    title.value = "Plans";
    title.dispatchEvent(new Event("input", { bubbles: true }));
  });
  await presses(APP, ".new-thread button", "New thread");
  await page.waitFor(APP, "the shared thread", () => document.querySelector(".readers")?.textContent === "Everyone in this thread reads this");
  const reads = () => page.call(APP, () => [document.querySelector(".aside input").checked, document.querySelector(".readers").textContent]);
  // A click on the tick's words turns it on. The keyboard is in the message, where it was: what is typed next is the message, and its space takes no tick away.
  await writes();
  await presses(APP, ".aside");
  await gets("TEXTAREA", "after a click on the words of the tick");
  await page.type("X Y");
  assert.deepEqual([await wrote(), await reads()], [["helX Ylo", 6], [true, "Only you and your Aqua read this"]]);
  // And one on the tick itself turns it off.
  await presses(APP, ".aside input");
  await gets("TEXTAREA", "after a click on the tick");
  await page.type("Z");
  assert.deepEqual([await wrote(), await reads()], [["helX YZlo", 7], [false, "Everyone in this thread reads this"]]);
  // Send takes nothing more once it was pressed: what is typed after a click on it is the next message.
  await presses(APP, ".compose-send button", "Send");
  await gets("TEXTAREA", "after a click on Send");
  await page.type("next");
  assert.deepEqual(await wrote(), ["next", 4]);
  step("a click on a switch beside the message leaves the keyboard in the message: the tick that asks one's Aqua alone, on and off, and Send");

  // ── Send by the keyboard ───────────────────────────────────
  // Somebody who uses no mouse goes to Send by Tab and presses it by Space or by Return. Send takes nothing once nothing is written, so the keyboard is in the message again: what they type next is the next message.
  const atSend = () => page.call(APP, () => document.hasFocus() && document.activeElement.matches(".compose-send button") && document.activeElement.textContent === "Send");
  for (const [key, presses] of [["Space", () => page.type(" ")], ["Return", () => page.key("Enter")]]) {
    for (let nth = 0; nth < 8 && !(await atSend()); nth++) await page.key("Tab");
    assert.equal(await atSend(), true, "Tab leads from the message to Send");
    await presses();
    await gets("TEXTAREA", `after ${key} at Send`);
    assert.deepEqual(await wrote(), ["", 0]);
    await page.type("on");
    assert.deepEqual(await wrote(), ["on", 2]);
  }
  step("Send pressed by Space or by Return at it leaves the keyboard in the message, and what is typed next is the next message");

  // ── the tick by the keyboard ───────────────────────────────
  // What the page says to somebody who does not see the line of who reads, each time it says something.
  await page.call(APP, () => {
    const told = document.querySelector('.composer .unseen[role="status"]');
    globalThis.said = [];
    new MutationObserver(() => globalThis.said.push(told.textContent)).observe(told, { childList: true, characterData: true, subtree: true });
  });
  const said = () => page.call(APP, () => globalThis.said);
  const atTick = () => page.call(APP, () => document.hasFocus() && document.activeElement === document.querySelector(".aside input"));
  /** Tab, from the message, until the tick has the keyboard. */
  const toTick = async () => {
    for (let nth = 0; nth < 8 && !(await atTick()); nth++) await page.key("Tab");
    assert.equal(await atTick(), true, "Tab leads from the message to the tick");
  };
  // Somebody who uses no mouse goes to the tick by Tab and turns it on by Space. It is the tick's own key, and the keyboard stays there.
  await writes();
  await toTick();
  await page.type(" ");
  assert.deepEqual([await atTick(), await wrote(), await reads()], [true, ["hello", 3], [true, "Only you and your Aqua read this"]]);
  // They type on. The words are the message's, at the place it was, and their space takes no tick away.
  await page.type("X Y");
  await gets("TEXTAREA", "after a letter at the tick");
  assert.deepEqual([await wrote(), await reads()], [["helX Ylo", 6], [true, "Only you and your Aqua read this"]]);
  // A key that writes nothing is the tick's own as before: the arrows, Escape, and a letter that is a command.
  await toTick();
  for (const key of ["ArrowDown", "ArrowLeft", "Escape", "Control+b"]) await page.key(key);
  assert.deepEqual([await atTick(), await wrote(), await reads()], [true, ["helX Ylo", 6], [true, "Only you and your Aqua read this"]]);
  // That the tick went on was said once, and nothing at any key since.
  assert.deepEqual(await said(), ["Only you and your Aqua read this"]);
  // Sent by Enter, it went to their Aqua alone, and the next one is for everyone again: that is said, once.
  await page.type("Z");
  await gets("TEXTAREA", "after another letter at the tick");
  assert.deepEqual(await wrote(), ["helX YZlo", 7]);
  await page.key("Enter");
  await page.waitFor(APP, "the tick off again", () => !document.querySelector(".aside input").checked);
  await until("what was said of the next message", async () => (await said()).length > 1);
  assert.deepEqual([await said(), await reads()], [["Only you and your Aqua read this", "Everyone in this thread reads this"], [false, "Everyone in this thread reads this"]]);
  step("at the tick itself Space turns it and a key that writes goes to the message, and who reads the next message is said once as that changes");

  console.log(`\n${passed} steps passed`);
});
