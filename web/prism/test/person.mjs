// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person does in Prism, in a real browser: signs on the account's
// pages, answers a card, stores a credential, and sends a message. The
// kernel document's address identifies the home in each proof.

import assert from "node:assert/strict";

import { click, says, until } from "./browser.mjs";

export const ACCOUNT = /\/account\/sign/;
export const APP = /\/_app\//;
export const CARD = "dialog.system[open] h2";
export const FORM = "dialog.form[open] h2";

/**
 * Waits until what was signed for in the page `kernel` is done and nothing of the kernel's stands there: a credential
 * that was stored has no page of its own, so what says that it is at work goes, and the page it was asked from shows
 * it. It is looked at twice, a moment apart: a card gives way to what says that its call is at work.
 */
export function rests(page, kernel) {
  const isBare = () => page.call(kernel, () => !document.querySelector("dialog.form")?.open && !document.querySelector("dialog.system")?.open);
  return until("what was signed for done, and nothing of the kernel's left standing", async () => {
    if (!(await isBare())) return false;
    await new Promise((resolve) => setTimeout(resolve, 300));
    return isBare();
  });
}
export const GUARD_MS = 400;

/**
 * In the kernel: watches the open card, frame by frame, until nothing has gone
 * from behind it for `ms`, and says how it stood. A form whose call the card
 * was raised for is there until that call is answered, and says that it closed
 * a little after it did: the card's guard begins anew with each.
 */
async function watched(ms) {
  const dialog = document.querySelector("dialog.system");
  const place = () => JSON.stringify(dialog.getBoundingClientRect());
  const first = place();
  const seen = { frames: 0, moved: false, hidden: false };
  const form = document.querySelector("dialog.form");
  let since = performance.now();
  const anew = () => void (since = performance.now());
  form.addEventListener("close", anew);
  while (performance.now() - since < ms) {
    if (form.open) anew();
    await new Promise(requestAnimationFrame);
    seen.frames++;
    seen.moved ||= place() !== first;
    seen.hidden ||= !dialog.open || !dialog.matches(":modal") || document.visibilityState !== "visible" || !dialog.checkVisibility({ opacityProperty: true, visibilityProperty: true });
  }
  form.removeEventListener("close", anew);
  const { x, y, width, height } = dialog.getBoundingClientRect();
  return { ...seen, inView: x >= 0 && y >= 0 && x + width <= innerWidth && y + height <= innerHeight, top: dialog.contains(document.elementFromPoint(x + 4, y + 4)) };
}

/** In the kernel: brings the end of the card before its person, as reading it does: a card longer than its window takes no approving answer before. */
function read() {
  const dialog = document.querySelector("dialog.system");
  dialog.scrollTop = dialog.scrollHeight;
}

/** In the kernel: presses the first `selector` whose text is `text` the moment its card is there, and says whether it found one. The card is closed as Escape closes it, and is back at once: a busy machine takes longer than a guard to get here. */
function soon(selector, text) {
  const dialog = document.querySelector("dialog.system");
  return new Promise((pressed) => {
    dialog.addEventListener("close", () => setTimeout(() => {
      const found = [...document.querySelectorAll(selector)].find((made) => made.textContent.trim() === text);
      found?.click();
      pressed(Boolean(found));
    }), { once: true });
    dialog.close();
  });
}

/** In the kernel: presses the open form's key once the page marks it as free, as its person does who has read it. */
export async function send() {
  while (document.body.getAttribute("data-held") !== "") await new Promise((again) => setTimeout(again, 20));
  document.querySelector("dialog.form button[type=submit]").click();
}

/** In the kernel: presses `Close` on the open page that has nothing to send, once the page's guard is over, as its person does who has read it. */
export async function shut() {
  while (document.body.getAttribute("data-held").includes("guard")) await new Promise((again) => setTimeout(again, 20));
  [...document.querySelectorAll("dialog.form[open] button")].find((made) => made.textContent === "Close").click();
}

/** In the kernel: fills the secret form. */
export function fill(kind, name, secret, hosts) {
  const of = document.querySelector("dialog.form select");
  of.value = kind;
  of.dispatchEvent(new Event("change"));
  const [named, typed, to] = document.querySelectorAll("dialog.form input");
  named.value = name;
  typed.value = secret;
  if (to) to.value = hosts;
  // The form fills in where in a request it goes, as the hosts are typed.
  to?.dispatchEvent(new Event("input"));
}

/** In the application: says `text` in the thread. */
export function say(text) {
  const box = document.querySelector(".composer textarea");
  box.value = text;
  // It is sent only once the box said that something was typed in it.
  box.dispatchEvent(new Event("input"));
  document.querySelector(".composer button.send").click();
}

/** What is done in `page` at the home whose kernel document's address matches `kernel`. */
export function person(page, kernel) {
  /**
   * Waits until the first `selector` that says `label` may be pressed, or a key
   * that waits for the guard alone: the page marks what is held back. No time
   * says that by itself. The guard begins anew with whatever moves meanwhile,
   * as a letter does whose font has come, and a press within it is rightly none.
   */
  async function free(selector, label) {
    // Of its window's new size a page hears as it is drawn next.
    await page.call(kernel, () => new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn))));
    await page.waitFor(kernel, label === undefined ? "that the guard is over" : `"${label}" that may be pressed`, (selector, label) => {
      const held = document.body.getAttribute("data-held");
      if (held.includes("guard")) return false;
      if (!selector) return true;
      const made = [...document.querySelectorAll(selector)].find((made) => made.textContent.trim() === label);
      return made !== undefined && !(made.getAttribute("data-waits") && held.includes(made.getAttribute("data-waits")));
    }, selector ?? "", label ?? "");
  }

  /** Presses that one once it may be pressed. */
  async function pressOnceFree(selector, label) {
    await free(selector, label);
    return page.call(kernel, click, selector, label);
  }

  /** Signs on the account's page, and waits to be back at the home's kernel document. */
  async function sign() {
    await page.waitFor(ACCOUNT, "the account's sign page", () => document.getElementById("sign") !== null);
    await page.call(ACCOUNT, () => void setTimeout(() => document.getElementById("sign").click()));
    await page.waitFor(kernel, "the application, back from signing", () => location.pathname === "/" && document.querySelector("iframe[src^='/_app/']") !== null);
  }

  /**
   * Answers the card titled `card` with the approving answer `label`: at once,
   * which is not taken; then, the card having stood still and in sight for the
   * whole of its guard, again, which is.
   */
  async function answer(card, label) {
    await page.waitFor(kernel, `the card "${card}"`, says, CARD, card);
    // Above all a card says stands the kernel's own line: this CYFR, and who is signed in.
    await page.waitFor(kernel, "whose card it is", () => document.querySelector("dialog.system").firstElementChild.matches(".whose") && document.querySelector("dialog.system .whose").textContent.startsWith(`${location.origin} `) && /^(@[^ ]+ )?\(…[0-9a-f]{8}\)/.test(document.querySelector("dialog.system .whose .who").textContent));
    assert.equal(await page.call(kernel, () => document.activeElement?.className), "safe", "the safe answer has the focus");
    assert.equal(await page.call(kernel, soon, "dialog.system button", label), true);
    const stood = await page.call(kernel, watched, GUARD_MS);
    assert.ok(stood.frames >= 5, "the card was watched frame by frame");
    assert.deepEqual({ ...stood, frames: 0 }, { frames: 0, moved: false, hidden: false, inView: true, top: true }, "the card stood still, in sight and on top for its guard");
    assert.equal(await page.call(kernel, says, CARD, card), true, "an approving click inside the guard isn’t taken");
    await page.call(kernel, read);
    await page.waitFor(kernel, "the card read to its end", () => !document.querySelector("dialog.system").hasAttribute("data-unread"));
    await page.call(kernel, click, "dialog.system button", label);
  }

  /** Stores a credential through the application's button, the kernel's form and a signature. */
  async function store(kind, name, secret, hosts) {
    await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
    await page.call(APP, click, "button", "Add a credential");
    await page.waitFor(kernel, "the secret form", says, FORM, "Add a credential");
    await page.call(kernel, fill, kind, name, secret, hosts);
    await page.call(kernel, send);
    await answer("Store this credential", "Sign");
    await sign();
    await rests(page, kernel);
  }

  return { sign, answer, store, free, pressOnceFree };
}
