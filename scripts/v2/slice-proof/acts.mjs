// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person does at this home beside what Prism's own proof has them do
// (`web/prism/test/person.mjs`): stores a credential that may be sent by any
// methods they name, pairs a chat with one of their bots, and presses
// something in a tincture with the pointer.

import { click, says } from "../../../web/prism/test/browser.mjs";
import { APP, FORM, TINCTURE, person as prisms } from "../../../web/prism/test/person.mjs";

/** In the kernel: fills the secret form and submits it. */
function fill(kind, name, secret, hosts, methods) {
  const [named, typed, to, , by] = document.querySelectorAll("dialog.form input");
  document.querySelector("dialog.form select").value = kind;
  named.value = name;
  typed.value = secret;
  to.value = hosts;
  by.value = methods;
  document.querySelector("dialog.form form").requestSubmit();
}

/** In the kernel: picks, each by its name, the chat app, the bot and what that app needs beside, in the pairing form's order, and submits it. */
function pick(...names) {
  for (const [nth, name] of names.entries()) {
    const field = document.querySelectorAll("dialog.form select")[nth];
    field.value = [...field.options].find(({ text }) => text === name).value;
    field.dispatchEvent(new Event("change"));
  }
  document.querySelector("dialog.form form").requestSubmit();
}

/** In a tincture: where the middle of the first `selector` whose text is `text` is, once it is there. */
function middle(selector, text) {
  const found = [...document.querySelectorAll(selector)].find((made) => made.textContent.trim() === text);
  if (!found) return undefined;
  found.scrollIntoView({ block: "center" });
  const { x, y, width, height } = found.getBoundingClientRect();
  return { x: x + width / 2, y: y + height / 2 };
}

/** What is done in `page` at the home whose kernel document's address matches `kernel`. */
export function person(page, kernel) {
  const { sign, answer } = prisms(page, kernel);
  const threadView = () => page.waitFor(APP, "the thread view", () => document.querySelector("textarea") !== null);

  /** Stores a credential that may be sent to `hosts` by `methods`, through the application's button, the kernel's form and a signature. */
  async function store(kind, name, secret, hosts, methods = "POST") {
    await threadView();
    await page.call(APP, click, "button", "Add a credential");
    await page.waitFor(kernel, "the secret form", says, FORM, "Add a credential");
    await page.call(kernel, fill, kind, name, secret, hosts, methods);
    await answer("Store this credential", "Sign");
    await sign();
    await page.waitFor(kernel, "the stored notice", says, FORM, "Stored");
    await page.call(kernel, click, "dialog.form button", "Close");
  }

  /** Asks to pair the chat app `app` with their bot `bot`, and with what it needs beside, each by its name. */
  async function asksToPair(app, bot, ...beside) {
    await threadView();
    await page.call(APP, click, "button", "Pair a chat");
    await page.waitFor(kernel, "the pairing form", says, FORM, "Pair a chat");
    await page.call(kernel, pick, app, bot, ...beside);
  }

  /** The same, signed for. Answers what they are shown once: the code and, for an app that posts what is written to it, the address and the word to give it. */
  async function pair(app, bot, ...beside) {
    await asksToPair(app, bot, ...beside);
    await answer("Pair a chat", "Sign");
    await sign();
    await page.waitFor(kernel, "the pairing code", says, FORM, "Send this code to your bot");
    const shown = await page.call(kernel, () => ["p", "dd", "dd:last-of-type"].map((where) => document.querySelector(`dialog.form ${where}`)?.textContent));
    await page.call(kernel, click, "dialog.form button", "Close");
    const [code, address, word] = shown;
    return { code, address, word };
  }

  /** Presses the first `selector` that shows `text` in the open tincture, with the pointer: where it is on the screen, whatever is over it there. */
  async function press(selector, text) {
    await page.waitFor(TINCTURE, "what is to be pressed", middle, selector, text);
    const [within, frame] = [await page.call(TINCTURE, middle, selector, text), await page.call(kernel, () => document.querySelector("iframe.tincture").getBoundingClientRect().toJSON())];
    const [x, y] = [frame.x + within.x, frame.y + within.y];
    for (const type of ["mousePressed", "mouseReleased"]) await page.devtools("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
  }

  return { sign, answer, store, asksToPair, pair, press };
}
