// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Prism's slice in a real browser, against the stub home with the headers a
// home sends: a person signs in, stores a secret and a bot's token and pairs
// a chat, each under a signature, sends a message and answers its card,
// answers the other kinds of card, and signs in anew after revocation.
//
//   node build.mjs && node test/proof.mjs

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, says, within } from "./browser.mjs";
import { FRAME_POLICY } from "./frame-policy.mjs";
import { ACCOUNT, APP, CARD, FORM, GUARD_MS, fill, person, say, send, shut } from "./person.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const SECRET = "sk-test-not-a-real-key-4729";
const TOKEN = "4729:test-not-a-real-bot-token";
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;

/** The home, the browser's page and what a person does in it: the proof's, from when it begins. */
let home, page, answer, sign, store, free, pressOnceFree;
const passed = [];
const step = (what) => {
  passed.push(what);
  console.log(`ok  ${what}`);
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** What `fn(...args)` throws or rejects with in the page at `where`, by name, or "allowed". */
const tried = (where, fn, ...args) =>
  page.call(where, fn, ...args).then(
    () => "allowed",
    (why) => why.message.split(":")[0],
  );

async function slice() {
  // ── the kernel document ──────────────────────────────────
  await page.goto(`${home.origin}/login`);
  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  assert.equal(await page.call(KERNEL, () => document.documentElement.getAttribute("data-account-directory")), home.accounts);
  assert.equal(await page.call(KERNEL, () => document.querySelector("iframe")), null);
  step("the kernel document names its account directory, and with no session shows sign-in and no frame");

  assert.equal(await tried(KERNEL, () => document.body.insertAdjacentHTML("beforeend", "<b>x</b>")), "TypeError");
  assert.equal(await tried(KERNEL, () => void (document.createElement("div").innerHTML = "<b>x</b>")), "TypeError");
  assert.equal(await page.call(KERNEL, () => getComputedStyle(document.querySelector("main")).position), "relative");
  step("Trusted Types refuse every HTML sink in the kernel document, and its stylesheet is adopted under its policy");

  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  assert.equal(await page.call(KERNEL, () => location.pathname + location.hash + document.cookie), "/");
  step("sign-in goes to the account's pages and back; the address is the home's own, the fragment is cleared and no script reads the session");

  // ── back, by the browser's own button ─────────────────────
  /** Goes back in the tab and says how the page there was loaded: "reload" once the browser had it in its memory. */
  const back = async () => {
    const was = await page.call(KERNEL, () => performance.timeOrigin);
    await page.call(KERNEL, () => void setTimeout(() => history.back()));
    await page.waitFor(KERNEL, "the application, by Back", (was) => performance.timeOrigin !== was && location.pathname === "/" && document.querySelector("iframe[src^='/_app/']") !== null, was);
    return page.call(KERNEL, () => [performance.getEntriesByType("navigation")[0].type, document.querySelector("header p").textContent]);
  };
  assert.deepEqual(await back(), ["reload", ""]);
  step("Back after signing in is the application, though the browser had the page that asked to sign in in its memory");

  // Nobody is in any more: to somebody who is, the page of a link is the home.
  await page.call(KERNEL, click, "button", "Sign out");
  await page.waitFor(KERNEL, "sign-in, once signed out", () => [...document.querySelectorAll("main .outside button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.goto(`${home.origin}/invite#${home.invite()}`);
  const joins = () => [...document.querySelectorAll("main .outside button")].some((made) => made.textContent === "Join this CYFR" && !made.hidden);
  const invited = /^http:\/\/127\.0\.0\.1:\d+\/invite$/;
  await page.waitFor(invited, "the invitation's button", joins);
  await page.call(invited, () => void setTimeout(() => location.reload()));
  await page.waitFor(invited, "the invitation's button, after a reload", () => performance.getEntriesByType("navigation")[0].type === "reload");
  await page.waitFor(invited, "the invitation's button, after a reload", joins);
  // The page says in its middle what the link does and where its person signs in, in sight, and its own button is the way on.
  const said = await page.call(invited, () => {
    const outside = document.querySelector("main .outside");
    const { top, bottom } = outside.getBoundingClientRect();
    // A long name of the account's pages wraps where the page is narrow: nothing of it is cut off at the side.
    const wraps = [...outside.querySelectorAll("p")].every((made) => getComputedStyle(made).overflowWrap === "anywhere");
    const main = document.querySelector("main");
    // It is the column of the app's own first page, in the middle: as far from the left as from the right, with Aqua over a title that stands in its middle. No key of the bar signs in: the way on is there once.
    const [column, title] = [outside.getBoundingClientRect(), outside.querySelector("h2").getBoundingClientRect()];
    const middle = Math.abs(column.left - (innerWidth - column.right)) <= 1 && Math.abs(title.left + title.width / 2 - innerWidth / 2) <= 1 && column.width <= 392;
    const once = [...document.querySelectorAll("header button")].filter((made) => made.checkVisibility()).length === 0 && outside.querySelectorAll("button").length === 1;
    return [[...outside.children].map((made) => made.textContent), top >= 0 && bottom <= innerHeight, wraps && main.scrollWidth <= main.clientWidth && document.documentElement.scrollWidth <= innerWidth, middle, once, outside.querySelector(".mark svg") !== null];
  });
  assert.deepEqual(said, [["", "You’re invited", "This link lets one person in: the first to sign in with it.", "Anyone who runs the computer this CYFR is on could read what you keep here.", `You sign in with your account at ${new URL(home.accounts).host} and come back here.`, "This isn’t my computer", "Join this CYFR"], true, true, true, true, true]);
  await page.call(invited, click, "main .outside button", "Join this CYFR");
  await sign();
  assert.deepEqual(await back(), ["reload", ""]);
  step("an invitation is still there when its page is loaded again and says what its link does, and once it is used Back is the application");

  // ── the application's frame ──────────────────────────────
  await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
  const { sandbox, allow } = FRAME_POLICY.application_frame;
  assert.deepEqual(await page.call(KERNEL, () => {
    const frame = document.querySelector("iframe[src^='/_app/']");
    return [frame.getAttribute("sandbox"), frame.getAttribute("allow")];
  }), [sandbox, allow]);
  assert.equal(await page.call(APP, () => origin), "null");
  assert.equal(await tried(APP, () => document.cookie), "SecurityError");
  assert.equal(await tried(APP, () => localStorage), "SecurityError");
  assert.equal(await tried(APP, () => parent.document), "SecurityError");
  assert.equal(await tried(APP, (url) => fetch(url), `${home.origin}/`), "TypeError");
  const dial = (url) =>
    new Promise((opened, refused) => {
      const socket = new WebSocket(url);
      socket.onopen = opened;
      socket.onerror = () => refused(new TypeError("refused"));
    });
  assert.equal(await tried(APP, dial, `${home.origin.replace("http", "ws")}/sync`), "TypeError");
  step("the application runs in an opaque origin: no cookie, storage, parent, fetch or socket");

  // ── a secret, sealed in the kernel and signed for ──────────
  await store("api_key", "OpenAI", SECRET, "api.openai.com");
  assert.deepEqual(home.opened.map(({ fields, binding }) => [fields, binding.destination.hosts, binding.kind]), [[{ value: SECRET }, ["api.openai.com"], "api_key"]]);
  assert.equal(home.heard.join("\n").includes(SECRET), false);
  assert.equal(await page.call(KERNEL, (secret) => JSON.stringify(sessionStorage).includes(secret), SECRET), false);
  step("a secret typed in the kernel's form is sealed there, signed for on the account's pages, and opened only by the teller");

  // ── a chat, paired with a bot's own credential ─────────────
  await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
  await page.call(APP, click, "button", "Connect a chat");
  await page.waitFor(KERNEL, "the pairing form", says, FORM, "Connect a chat");
  assert.equal(await page.call(KERNEL, () => [document.querySelector("dialog.form").firstElementChild.className, document.querySelector("dialog.form .whose").textContent].join(": ")), `whose: ${home.origin} @me (…a11ce001)`, "a form stands under the kernel's own line");
  await page.call(KERNEL, send);
  await page.waitFor(KERNEL, "what is missing", () => document.querySelector("dialog.form .status").textContent === "Telegram needs a Chat bot token for api.telegram.org. Add what is missing under Settings → Credentials first.");
  assert.equal(home.heard.some((text) => text.includes('"channel.pair"')), false, "the home was asked to pair nothing");
  await page.call(KERNEL, click, "dialog.form button", "Cancel");
  step("an API key is no bot: with no chat credential stored, there is nothing to pair");

  await store("chat", "Telegram bot", TOKEN, "api.telegram.org");
  assert.deepEqual(home.opened.map(({ fields, binding }) => [fields.value, binding.kind]), [[SECRET, "api_key"], [TOKEN, "chat"]]);
  await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
  await page.call(APP, click, "button", "Connect a chat");
  await page.waitFor(KERNEL, "the pairing form", says, FORM, "Connect a chat");
  assert.deepEqual(await page.call(KERNEL, () => [...document.querySelectorAll("dialog.form option")].map((option) => option.textContent)), ["Telegram", "Slack", "Discord", "WhatsApp", "A script or app of your own", "Telegram bot"]);
  await page.call(KERNEL, send);
  await answer("Connect a chat", "Sign");
  await sign();
  await page.waitFor(KERNEL, "the pairing code", says, FORM, "Send this code to your bot");
  assert.equal(await page.call(KERNEL, () => document.querySelector("dialog.form p").textContent), "PAIR-4729");
  await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
  assert.equal(await page.call(APP, () => document.documentElement.innerHTML.includes("PAIR-4729")), false);
  await page.call(KERNEL, shut);
  const pairings = home.heard.map((text) => JSON.parse(text)).filter(({ op, confirmation }) => op === "channel.pair" && confirmation);
  assert.equal(pairings.length, 1);
  step("a bot's token is stored as a chat credential of its own, and a chat is paired with it once, its code shown by the kernel alone");

  // ── a card left to be signed, and Back ─────────────────────
  await page.call(APP, click, "button", "Add a credential");
  await page.waitFor(KERNEL, "the secret form", says, FORM, "Add a credential");
  await page.call(KERNEL, fill, "api_key", "Unused", SECRET, "api.example.com");
  await page.call(KERNEL, send);
  await answer("Store this credential", "Sign");
  await page.waitFor(ACCOUNT, "the account's sign page", () => document.getElementById("sign") !== null);
  await page.call(ACCOUNT, () => void setTimeout(() => history.back()));
  await page.waitFor(KERNEL, "the card, back from the account's page", says, CARD, "Store this credential");
  await page.waitFor(KERNEL, "the socket back", () => document.querySelector("header p").textContent === "");
  await pressOnceFree("dialog.system button", "Cancel");
  await page.waitFor(KERNEL, "that what was filled in goes with it", () => document.querySelector("dialog.system .status").textContent === "Press Cancel again to discard what you filled in.");
  await pressOnceFree("dialog.system button", "Cancel");
  await page.waitFor(KERNEL, "the card cancelled", () => !document.querySelector("dialog.system").open);
  assert.equal(home.opened.length, 2);
  step("back from the account's page without signing, the card is still answered: it is cancelled, and nothing is stored");

  // ── no form over a card ────────────────────────────────────
  await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
  await page.call(APP, click, "button", "Connect a chat");
  await page.waitFor(KERNEL, "the pairing form", says, FORM, "Connect a chat");
  const waits = home.raise({ kind: "line", title: "Send a request?", verdicts: ["deny", "allow_once", "allow_always"] });
  await page.waitFor(KERNEL, "a card over the form", says, CARD, "Send a request?");
  const onTop = () => {
    const at = (made) => {
      const { x, y, width, height } = made.getBoundingClientRect();
      return document.elementFromPoint(x + width / 2, y + height / 2);
    };
    return [...document.querySelectorAll("dialog.form button")].every((made) => at(made) !== made) && [...document.querySelectorAll("dialog.system button")].every((made) => at(made) === made);
  };
  assert.equal(await page.call(KERNEL, onTop), true, "the card is over the form, and the form's buttons take no click");
  await page.call(APP, click, "button", "Add a credential");
  await sleep(150);
  assert.equal(await page.call(KERNEL, says, FORM, "Connect a chat"), true, "the application opens no other form while a card waits");
  await page.call(KERNEL, () => document.querySelector("dialog.form").close());
  await page.call(APP, click, "button", "Add a credential");
  await sleep(150);
  assert.equal(await page.call(KERNEL, () => document.querySelector("dialog.form").open), false, "nor any form at all");
  // It has stood for its guard since it was shown: the form beneath it closing is nothing to it.
  await pressOnceFree("dialog.system button", "Allow once");
  assert.equal(await within(waits, "the card's answer at the home"), "allow_once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  step("a card is shown over an open form and takes the clicks, and the application opens no form while a card waits");

  // ── a message, its turn, and its line card ─────────────────
  await page.call(APP, say, "What is the weather?");
  await page.waitFor(APP, "the turn at its card", () => document.querySelector(".turn").textContent === "Ada is waiting for your answer.Answer");
  await answer("Send your OpenAI key?", "Allow once");
  await page.waitFor(APP, "the Aqua's answer", () => document.querySelectorAll(".said li").length === 2);
  assert.deepEqual(await page.call(APP, () => [...document.querySelectorAll(".said li")].map((said) => [said.className, said.textContent])), [
    ["mine", "What is the weather?"],
    ["theirs", "You said: What is the weather?"],
  ]);
  assert.equal(await page.call(KERNEL, () => document.querySelector("dialog.system").open), false);
  step("a message is sent and its turn streams; the line card stands still for its guard, and is settled by the kernel");

  // Escape closes a dialog whatever its page says, pressed again or before anything else was: a card comes straight back.
  const kept = home.raise({ kind: "line", title: "Send a request?", verdicts: ["deny", "allow_once", "allow_always"] });
  await page.waitFor(KERNEL, "the card", says, CARD, "Send a request?");
  const standing = () => {
    const dialog = document.querySelector("dialog.system");
    return [dialog.open, dialog.matches(":modal"), dialog.querySelector("h2").textContent, document.activeElement?.className];
  };
  const loaded = () => page.call(APP, () => performance.timeOrigin);
  const since = await loaded();
  // Pressed by the page itself, the moment it is back: a card that just came back takes no approving click, however busy the machine is.
  await page.call(KERNEL, () => {
    const dialog = document.querySelector("dialog.system");
    const press = () => void ((globalThis.back = dialog.open), [...dialog.querySelectorAll("button")].find((made) => made.textContent === "Allow once").click());
    dialog.addEventListener("close", () => setTimeout(press), { once: true });
  });
  for (let press = 1; press <= 3; press++) {
    for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
    await sleep(60);
    assert.deepEqual(await page.call(KERNEL, standing), [true, true, "Send a request?", "safe"], `after Escape ${press}`);
  }
  assert.equal(await page.call(KERNEL, () => globalThis.back), true, "it was pressed once it was back");
  await pressOnceFree("dialog.system button", "Allow once");
  assert.equal(await within(kept, "the card's answer at the home"), "allow_once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  assert.equal(await loaded(), since, "the application, which the browser gives the focus back between the two, is the one there was");
  step("Escape pressed three times closes no card: it stays asked, in the top layer, and is answered after its guard, and the application beneath stays as it is");

  await page.call(APP, say, "And tomorrow?");
  await page.waitFor(KERNEL, "the card", says, CARD, "Send your OpenAI key?");
  // The application says that once to whoever does not see the page, and dims nothing itself: the kernel's card lies over it here, with what dims it.
  assert.deepEqual(await page.call(APP, () => [document.querySelector(".asking").textContent, document.querySelector(".asked").hidden]), ["A card from this CYFR is open.", true]);
  await page.call(APP, click, "button", "Stop");
  await page.waitFor(KERNEL, "the withdrawn card to close", () => !document.querySelector("dialog.system").open);
  await page.waitFor(APP, "the turn over", () => document.querySelector(".turn").textContent === "" && document.querySelector(".said > li:last-child").textContent === "Ada was stopped before answering.");
  step("a turn waiting at a card is stopped from the thread, and its card is withdrawn");

  // A card that moves is not answered where it lands: its guard starts anew.
  await page.call(APP, say, "And the day after?");
  await page.waitFor(KERNEL, "the card", says, CARD, "Send your OpenAI key?");
  await free("dialog.system button", "Allow once");
  const placed = () => JSON.stringify(document.querySelector("dialog.system").getBoundingClientRect());
  const before = await page.call(KERNEL, placed);
  // A script sees the card moved before its window is told of its size, which is as the next frame is drawn: nobody presses in between.
  await page.call(KERNEL, () => addEventListener("resize", () => void (globalThis.resized = true), { once: true }));
  await page.resize(1000, 700);
  await page.waitFor(KERNEL, "the card moved", (was) => globalThis.resized && JSON.stringify(document.querySelector("dialog.system").getBoundingClientRect()) !== was, before);
  await page.call(KERNEL, click, "dialog.system button", "Allow once");
  await sleep(100);
  assert.equal(await page.call(KERNEL, says, CARD, "Send your OpenAI key?"), true, "a click on a card that just moved isn’t taken");
  await answer("Send your OpenAI key?", "Allow once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  await page.resize(1280, 900);
  step("a card that moved under the pointer takes no approving click until it has stood still again");

  // ── a press, and the window's focus ────────────────────────
  let pressed;
  let spot;
  /** Raises the card, and finds its approving answer. */
  const raises = async () => {
    pressed = home.raise({ kind: "line", title: "Send a request?", verdicts: ["deny", "allow_once", "allow_always"] });
    await page.waitFor(KERNEL, "the card", says, CARD, "Send a request?");
    spot = await page.call(KERNEL, () => {
      const { x, y, width, height } = [...document.querySelectorAll("dialog.system button")].find((made) => made.textContent === "Allow once").getBoundingClientRect();
      return { x: x + width / 2, y: y + height / 2 };
    });
  };
  await raises();
  const mouse = (type) => page.devtools("Input.dispatchMouseEvent", { type, ...spot, button: "left", clickCount: 1 });
  const enter = (type, more = {}) => page.devtools("Input.dispatchKeyEvent", { type, key: "Enter", code: "Enter", windowsVirtualKeyCode: 13, ...more });
  // The kernel's page says when it last heard that its window has the focus back, or is seen again, and when a pointer last went down in it.
  await page.call(KERNEL, () => {
    globalThis.heard = {};
    const back = () => void (heard.back = performance.now());
    addEventListener("focus", (event) => void (event.target === globalThis && back()), true);
    addEventListener("visibilitychange", () => void (document.visibilityState === "visible" && back()), true);
    addEventListener("pointerdown", () => void (heard.down = performance.now()), true);
  });
  /** Another window takes the focus, as one that opens over this one does, and gives it back. */
  const away = async () => {
    const { targetId } = await page.devtools("Target.createTarget", { url: "about:blank" });
    await page.waitFor(KERNEL, "the focus gone", () => !document.hasFocus());
    await sleep(GUARD_MS + 50);
    await page.devtools("Page.bringToFront");
    return () => page.devtools("Target.closeTarget", { targetId });
  };
  const stands = async (why) => {
    await sleep(100);
    assert.equal(await page.call(KERNEL, says, CARD, "Send a request?"), true, why);
  };
  /**
   * Another window has the focus and gives it back, the pointer goes down on
   * the approving answer as it does, and `lifts` lets it go. The card stands
   * then: that is asked wherever the page heard of the press within the
   * guard's time of hearing that the focus is back, or before it heard that
   * at all. A press that a busy machine made later than that is one made in
   * good time, which the card may take: it says nothing here, and is made
   * again, on a card raised anew where it was taken.
   */
  const returns = async (lifts, why) => {
    for (let round = 1; ; round++) {
      await free("dialog.system button", "Allow once");
      await page.call(KERNEL, () => void (heard.back = heard.down = undefined));
      const close = await away();
      await mouse("mousePressed");
      await lifts();
      await sleep(100);
      const { back, down } = await page.call(KERNEL, () => ({ ...heard }));
      const stood = await page.call(KERNEL, says, CARD, "Send a request?");
      await close();
      assert.notEqual(down, undefined, "the press reached the kernel's page");
      if (back === undefined || down - back < GUARD_MS - 100) return assert.equal(stood, true, why);
      assert.ok(round < 6, `the press came later than the guard's time six times: ${Math.round(down - back)} ms after the focus the last time`);
      if (stood) continue;
      assert.equal(await within(pressed, "the card's answer at the home"), "allow_once");
      await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
      await raises();
    }
  };
  await returns(() => mouse("mouseReleased"), "a press as the window gets the focus back isn’t taken");
  step("a card whose window lost the focus and has it back takes no approving press until it has stood again");

  await returns(async () => {
    await free("dialog.system button", "Allow once");
    await mouse("mouseReleased");
  }, "a button that went down before the card was armed gives nothing as it comes up");
  // The press left the focus on the approving answer. A key that was down before presses nothing there, and neither does one that repeats.
  await enter("keyDown", { text: "\r", autoRepeat: true });
  await enter("keyDown", { text: "\r", autoRepeat: true });
  await enter("keyUp");
  await stands("a key that was held down answers nothing");
  await enter("keyDown", { text: "\r" });
  await enter("keyDown", { text: "\r", autoRepeat: true });
  await enter("keyUp");
  await stands("a key that repeated answers nothing");
  // Enter answers as it comes up, and not while it is down.
  await enter("keyDown", { text: "\r" });
  await stands("Enter answers nothing while it is down");
  await enter("keyUp");
  assert.equal(await within(pressed, "the card's answer at the home"), "allow_once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  step("an answer is pressed by a key that went down on it once it was armed, as it comes up, and by no button or key that was down before");

  // ── a card longer than its window ──────────────────────────
  const headers = Array.from({ length: 32 }, (_, at) => ({ label: `Header ${at + 1}`, value: `value-${at + 1} `.repeat(12), untrusted: true }));
  const long = home.raise({ kind: "line", title: "Send a long request?", sentence: "Your Aqua asks a tool to send it.", facts: headers, verdicts: ["deny", "allow_once", "allow_always"] });
  await page.waitFor(KERNEL, "the long card", says, CARD, "Send a long request?");
  const opened = () => {
    const dialog = document.querySelector("dialog.system");
    const box = dialog.getBoundingClientRect();
    /** Whether all of `made` is in the part of the card that is drawn. */
    const seen = (made) => {
      const { top, bottom } = made.getBoundingClientRect();
      return top >= box.top && bottom <= Math.min(box.bottom, innerHeight);
    };
    return {
      longer: dialog.scrollHeight > dialog.clientHeight,
      at: dialog.scrollTop,
      title: seen(dialog.querySelector("h2")),
      answers: [...dialog.querySelectorAll(".answers button")].filter(seen).length,
      unread: dialog.querySelector(".more").textContent,
      focus: document.activeElement?.textContent,
    };
  };
  const unread = { longer: true, at: 0, title: true, answers: 4, unread: "More below. Read to the end first.", focus: "Deny" };
  assert.deepEqual(await page.call(KERNEL, opened), unread);
  // Escape closes it and it comes straight back: it is read from where its person was, not from its end.
  for (const type of ["keyDown", "keyUp"]) await page.devtools("Input.dispatchKeyEvent", { type, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27 });
  await sleep(100);
  assert.deepEqual(await page.call(KERNEL, opened), unread);
  // Nothing approves it before its end was before its person.
  await pressOnceFree("dialog.system button", "Allow once");
  assert.equal(await Promise.race([long, sleep(150).then(() => "nothing")]), "nothing", "it wasn’t read");
  await page.call(KERNEL, () => {
    const dialog = document.querySelector("dialog.system");
    dialog.scrollTop = dialog.scrollHeight;
  });
  await page.waitFor(KERNEL, "the card read", () => !document.querySelector("dialog.system").hasAttribute("data-unread"));
  assert.equal((await page.call(KERNEL, opened)).answers, 4, "the answers are in view at its end as at its beginning");
  await pressOnceFree("dialog.system button", "Allow once");
  assert.equal(await within(long, "the card's answer at the home"), "allow_once");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open);
  step("a card that is longer than its window opens at its beginning with its answers in view, and takes no approving one before it was read to its end");

  // ── a card whose time counts down ──────────────────────────
  const timed = home.raise({ kind: "line", title: "Send it in time?", verdicts: ["deny", "allow_once", "allow_always"], deadline: Date.now() + 600_000 });
  await page.waitFor(KERNEL, "the card with its time", says, CARD, "Send it in time?");
  /** The page's clock goes on to where so many seconds are left: what the card says of its time then, how many lines that has, and where its answers stand. */
  const counts = async (seconds) => {
    await page.call(KERNEL, (seconds) => {
      globalThis.since ??= Date.now;
      const ahead = 600_000 - seconds * 1_000;
      Date.now = () => since() + ahead;
    }, seconds);
    await sleep(120);
    return page.call(KERNEL, () => {
      const time = document.querySelector("dialog.system .time");
      const written = document.createRange();
      written.selectNodeContents(time.firstElementChild);
      return {
        says: time.textContent.replace(/\d+/g, "0"),
        lines: new Set([...written.getClientRects()].map(({ top }) => Math.round(top))).size,
        held: document.body.getAttribute("data-held"),
        at: [...document.querySelectorAll("dialog.system .answers button")].map((made) => [made.textContent, ...["x", "y", "width", "height"].map((side) => made.getBoundingClientRect()[side])]),
      };
    });
  };
  const lines = new Set();
  for (const width of [320, 360, 375, 390, 430]) {
    await page.resize(width, 740);
    await free();
    const first = await counts(300);
    assert.match(first.says, /^This can be answered until /);
    lines.add(first.lines);
    for (const seconds of [118, 98, 9, -5]) {
      const now = await counts(seconds);
      lines.add(now.lines);
      assert.deepEqual([now.at, now.held], [first.at, ""], `the answers stay where they are and as they are with ${seconds} seconds left, ${width} pixels wide`);
    }
    assert.equal((await counts(-5)).says, "Time’s up. Waiting for this CYFR to say what happened.");
  }
  // It was tried where that matters: the time is written on one line at one moment and on more at another.
  assert.ok(lines.has(1) && lines.has(2), [...lines].join());
  // Whatever else moves the answers has them wait anew, before a press can come: the press that was on its way for one of them is none on another.
  await page.resize(390, 740);
  await free();
  const isMoved = await page.call(KERNEL, async () => {
    const [status, answer] = [document.querySelector("dialog.system .status"), [...document.querySelectorAll("dialog.system button")].find((made) => made.textContent === "Allow once")];
    const before = answer.getBoundingClientRect().y;
    status.textContent = "Not now. ".repeat(20);
    await null;
    answer.click();
    return answer.getBoundingClientRect().y !== before;
  });
  assert.equal(isMoved, true, "the answers moved");
  await sleep(100);
  assert.equal(await page.call(KERNEL, says, CARD, "Send it in time?"), true, "a press as they moved isn’t taken");
  // Set aside, it is counted in the bar, and so is another: nothing beside the count and nothing of the page beneath moves as that counts down.
  const other = home.raise({ kind: "line", title: "And this one?", verdicts: ["deny", "allow_once"], deadline: Date.now() + 900_000 });
  await pressOnceFree("dialog.system button", "Later");
  await page.waitFor(KERNEL, "the other card", says, CARD, "And this one?");
  await pressOnceFree("dialog.system button", "Later");
  await page.waitFor(KERNEL, "both counted", () => document.querySelector("header .aside").textContent.startsWith("2 cards") && !document.querySelector("dialog.system").open);
  const barred = async (seconds) => {
    await page.call(KERNEL, (seconds) => {
      const ahead = 600_000 - seconds * 1_000;
      Date.now = () => since() + ahead;
    }, seconds);
    await sleep(120);
    return page.call(KERNEL, () => {
      const at = (made) => ["x", "y", "width", "height"].map((side) => made.getBoundingClientRect()[side]);
      return { says: document.querySelector("header .aside").textContent, at: [document.querySelector("header"), document.querySelector("main"), ...document.querySelectorAll("header button:not([hidden])")].map(at), fits: document.documentElement.scrollWidth <= innerWidth };
    });
  };
  for (const width of [320, 390, 480, 520, 560, 600, 700]) {
    await page.resize(width, 740);
    const first = await barred(300);
    assert.match(first.says, /^2 cards, one until /);
    assert.equal(first.fits, true, `${width}`);
    for (const seconds of [119, 98, 9, -5]) assert.deepEqual((await barred(seconds)).at, first.at, `the bar and the page stay where they are with ${seconds} seconds left, ${width} pixels wide`);
    assert.equal((await barred(-5)).says, "2 cards, one out of time");
  }
  await page.call(KERNEL, () => void (Date.now = since));
  await page.resize(1280, 900);
  await page.call(KERNEL, () => document.querySelector("header .aside").click());
  for (const [asked, title] of [[timed, "Send it in time?"], [other, "And this one?"]]) {
    await page.waitFor(KERNEL, "the card again", says, CARD, title);
    await pressOnceFree("dialog.system button", "Allow once");
    assert.equal(await within(asked, "the card's answer at the home"), "allow_once");
  }
  await page.waitFor(KERNEL, "the cards answered", () => !document.querySelector("dialog.system").open);
  step("a card's answers stand still as its time counts down and is over, on every telephone, and so do the bar and the page beneath the count; whatever else moves an answer has all wait anew");

  // ── a card set aside ───────────────────────────────────────
  const aside = home.raise({ kind: "line", title: "Send it later?", verdicts: ["deny", "allow_once", "allow_always"] });
  await page.waitFor(KERNEL, "the card to set aside", says, CARD, "Send it later?");
  await pressOnceFree("dialog.system button", "Later");
  // Nothing is over the application any more, the bar counts what waits, and the home has heard no answer.
  const counted = () => {
    const count = document.querySelector("header button.aside");
    const frame = document.querySelector("iframe");
    const { x, y, width, height } = frame.getBoundingClientRect();
    return [document.querySelector("dialog.system").open, count.hidden, count.textContent, document.elementFromPoint(x + width / 2, y + height / 2) === frame];
  };
  await page.waitFor(KERNEL, "the card set aside", () => !document.querySelector("dialog.system").open);
  assert.deepEqual(await page.call(KERNEL, counted), [false, false, "1 card waiting", true]);
  assert.equal(await Promise.race([aside, sleep(300).then(() => "waits")]), "waits");
  // Pressed, the count asks it again, and it is answered as ever.
  await page.call(KERNEL, click, "header button.aside", "1 card waiting");
  await page.waitFor(KERNEL, "the card, asked again", says, CARD, "Send it later?");
  await pressOnceFree("dialog.system button", "Deny");
  assert.equal(await within(aside, "the answer of the card that was set aside"), "deny");
  await page.waitFor(KERNEL, "the card answered", () => !document.querySelector("dialog.system").open && document.querySelector("header button.aside").hidden);
  step("a card is set aside with Later: nothing is over the application, the bar counts it, the home hears no answer, and from the count it is asked again and answered");

  // ── the other kinds of card ────────────────────────────────
  const payload = '{"to":"sam@example.com","body":"<img src=x onerror=alert(1)>"}';
  const ask = home.raise({ kind: "ask", title: "Send an email", sentence: "Tell Sam the build is green", verdicts: ["deny", "allow_once", "allow_always"], payload });
  const restored = home.raise({ kind: "news", title: "This CYFR was restored", sentence: "These were suspended.", facts: [{ label: "Credential", value: "OpenAI", untrusted: false }], verdicts: ["dismiss"] });
  const drawn = () => [document.querySelector("dialog.system").className, ...[...document.querySelectorAll("dialog.system > :is(p.from, code, pre), dialog.system button")].map((made) => made.textContent)];
  await page.waitFor(KERNEL, "the ask", says, CARD, "Send an email");
  assert.deepEqual(await page.call(KERNEL, drawn), ["system ask", payload, "Deny", "Allow once", "Always allow", "Later"]);
  assert.equal(await page.call(KERNEL, () => document.querySelector("dialog.system img")), null);
  await answer("Send an email", "Allow once");
  await page.waitFor(KERNEL, "the checklist", says, CARD, "This CYFR was restored");
  assert.deepEqual(await page.call(KERNEL, drawn), ["system news", "Dismiss", "Later"]);
  assert.equal(await page.call(KERNEL, () => document.activeElement?.textContent), "Dismiss");
  await pressOnceFree("dialog.system button", "Dismiss");
  assert.deepEqual(await within(Promise.all([ask, restored]), "the cards' answers at the home"), ["allow_once", "dismiss"]);
  await page.waitFor(KERNEL, "no card", () => !document.querySelector("dialog.system").open);
  // What a file is written with, as the desktop app's window draws it too.
  const markup = "<img src=x onerror=alert(1)>";
  const unseen = "7 more characters aren't shown here.";
  const written = home.raise({ kind: "line", line: "storage", title: "Write a file", verdicts: ["deny", "allow_once"], writes: { parts: [{ is: "gone", text: "the former" }, { is: "new", text: markup }], beside: unseen } });
  await page.waitFor(KERNEL, "the file's card", says, CARD, "Write a file");
  const file = () => [[...document.querySelectorAll("dialog.system .file > div")].map((part) => [part.className, part.lastElementChild.textContent]), document.querySelector("dialog.system .answers").previousElementSibling.textContent, document.querySelector("dialog.system img")];
  assert.deepEqual(await page.call(KERNEL, file), [[["gone", "the former"], ["new", markup]], unseen, null]);
  await answer("Write a file", "Deny");
  assert.equal(await within(written, "the answer of the file's card"), "deny");
  await page.waitFor(KERNEL, "no card", () => !document.querySelector("dialog.system").open);
  step("an ask, a restore's checklist and a file's card are drawn as text with their own answers, and settled by the kernel");

  // ── a card with long names for its facts ───────────────────
  const entry = "ent_01a09fee-07cc-791f-a598-e7f90608c9e2";
  const given = [
    ["New environment variables", 'TZ: "CET"'],
    ["Environment variables given again, after you took them back or changed them", `API_TOKEN: credential “Work” (${entry})`],
    ["Provider keys given again, after you took them back or changed them", `Anthropic: credential “Work” (${entry}), sent to https://gateway.example/v1`],
    ["Command", "cyfr-claude-code claude"],
  ];
  const named = home.raise({ kind: "line", title: "Change this program?", facts: given.map(([label, value]) => ({ label, value, untrusted: false })), verdicts: ["deny", "allow_once"] });
  await page.waitFor(KERNEL, "the card with long names", says, CARD, "Change this program?");
  /** What of the card is out of view to a side, and the least of a line that what a fact says has. */
  const beside = () => {
    const dialog = document.querySelector("dialog.system");
    const within = dialog.getBoundingClientRect();
    const drawn = [...dialog.querySelectorAll("dt, dd")];
    const line = dialog.querySelector("dl").getBoundingClientRect().width;
    return {
      out: drawn.filter((made) => made.getBoundingClientRect().left < within.left || made.getBoundingClientRect().right > within.right).map((made) => made.textContent),
      scrolls: dialog.scrollWidth > dialog.clientWidth,
      half: [...dialog.querySelectorAll("dd")].every((made) => made.getBoundingClientRect().width >= line / 2),
    };
  };
  for (const width of [1280, 360, 240]) {
    await page.resize(width, 900);
    await page.waitFor(KERNEL, "the card at its width", (most) => innerWidth === most && document.querySelector("dialog.system").getBoundingClientRect().right <= most, width);
    assert.deepEqual(await page.call(KERNEL, beside), { out: [], scrolls: false, half: true }, `${width} wide`);
  }
  await page.resize(1280, 900);
  await page.waitFor(KERNEL, "the card at its width", (wide) => innerWidth === wide, 1280);
  await pressOnceFree("dialog.system button", "Deny");
  assert.equal(await within(named, "the card's answer at the home"), "deny");
  await page.waitFor(KERNEL, "the card with long names answered", () => !document.querySelector("dialog.system").open);
  step("what a card says is in view beside however long a name, in the narrowest window too");

  // ── the session ends ─────────────────────────────────────
  await page.call(APP, click, "button", "Add a credential");
  await page.waitFor(KERNEL, "the secret form", says, FORM, "Add a credential");
  await page.call(KERNEL, (secret) => void (document.querySelector("dialog.form input[type=password]").value = secret), SECRET);
  void home.raise({ kind: "line", title: "Send your OpenAI key?", verdicts: ["deny", "allow_once"] });
  await page.waitFor(KERNEL, "a card over the form", says, CARD, "Send your OpenAI key?");
  home.signOut();
  await page.waitFor(KERNEL, "sign-in", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  // A line passes over the page that says what became of them: under the kernel's line and over Aqua, in sight. It comes in over a moment, and is measured once it is there whole.
  await page.waitFor(KERNEL, "the line that says they were signed out", () => {
    const line = document.querySelector("main .outside > .passing");
    return line?.textContent === "You were signed out." && getComputedStyle(line).opacity === "1";
  });
  assert.deepEqual(await page.call(KERNEL, () => {
    const [line, bar, mark] = ["main .outside > .passing", "header", "main .outside .mark"].map((one) => document.querySelector(one).getBoundingClientRect());
    return [line.top >= bar.bottom, line.bottom <= mark.top, line.left >= 0 && line.right <= innerWidth, Number(getComputedStyle(document.querySelector("main .outside > .passing")).opacity) > 0];
  }), [true, true, true, true]);
  const left = () => [document.querySelectorAll("iframe").length, document.querySelectorAll("dialog[open]").length, document.querySelectorAll("dialog.form input").length, document.querySelector("header p").textContent];
  assert.deepEqual(await page.call(KERNEL, left), [0, 0, 0, "Sign in to open this CYFR."]);
  await sleep(600);
  assert.deepEqual(await page.call(KERNEL, left), [0, 0, 0, "Sign in to open this CYFR."]);
  // The page is the first page, and says no reasons: those stand behind the quiet question under its key.
  assert.deepEqual(await page.call(KERNEL, () => [[...document.querySelectorAll("main .outside > :is(h2, p:not(.passing))")].map((made) => made.textContent), document.querySelector("main .outside details").open, document.querySelector("main .outside summary").textContent]), [["Welcome to this CYFR", `You sign in with your account at ${new URL(home.accounts).host} and come back here.`], false, "Signed out, not a member, or just installed it?"]);
  step("a revoke ends the session at once: no frame, no card, no form nor what was typed in it, and nothing is opened again");

  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  await page.waitFor(APP, "a new application realm", () => document.querySelector(".composer textarea") !== null);
  assert.equal(await page.call(KERNEL, () => document.querySelectorAll("dialog.form[open]").length), 0);
  step("signing in again opens a fresh application realm with no open form");

  const provoked = /TrustedHTML|Content Security Policy|favicon\.ico|focus-without-user-activation|Page entered Back-Forward Cache|^Refused: Answer the card first\./;
  const own = page.troubles.filter((trouble) => !provoked.test(trouble));
  assert.deepEqual(own, [], "no error of Prism's own");
  console.log(`\n${passed.length} steps passed`);
}

// Its home and its browser are ended however it goes: done, failed, out of time or told to stop.
await proof(async (keep) => {
  // The account's pages are on a site of their own, as they are for everybody: a browser gives each site a process, and each process its own copy of a tab's storage.
  home = keep(await stubHome({ dist: at("../dist"), accounts: "https://accounts.test" }));
  page = keep(await browser());
  await page.serve(home.accounts, home.signPage);
  ({ answer, sign, store, free, pressOnceFree } = person(page, KERNEL));
  await slice().catch((why) => {
    console.error(`\nFAILED after ${passed.length} steps`);
    console.error(page.troubles.join("\n"));
    throw why;
  });
});
