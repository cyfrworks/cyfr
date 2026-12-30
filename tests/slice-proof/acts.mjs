// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a person does at this home beside what Prism's own proof has them do
// (`web/prism/test/person.mjs`): stores a credential that may be sent by any
// methods they name and pairs a chat with one of their bots.

import { click, says } from "../../web/prism/test/browser.mjs";
import { APP, FORM, person as prisms } from "../../web/prism/test/person.mjs";

/** In the kernel: fills the secret form and submits it. */
function fill(kind, name, secret, hosts, methods) {
  const of = document.querySelector("dialog.form select");
  of.value = kind;
  of.dispatchEvent(new Event("change"));
  const [named, typed, to, by] = document.querySelectorAll("dialog.form input");
  named.value = name;
  typed.value = secret;
  // A signing secret is sent nowhere, and its form asks for no address. Where in
  // a request any other goes the form fills in, as the hosts are typed.
  if (to) to.value = hosts;
  to?.dispatchEvent(new Event("input"));
  if (by) by.value = methods;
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

/** What is done in `page` at the home whose kernel document's address matches `kernel`. */
export function person(page, kernel) {
  const { sign, answer } = prisms(page, kernel);
  const threadView = () => page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);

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

  return { sign, answer, store, asksToPair, pair };
}
