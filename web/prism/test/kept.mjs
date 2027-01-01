// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a browser makes of a secret that is typed, in one that offers to keep
// passwords as a person's own does: with a window, and with nothing told to
// it of passwords. Chrome writes down what it decides of each form it sees,
// on a page of its own. A plain password is typed first, which it offers to
// keep, so that a browser which offers nothing at all proves nothing here.
//
//   node build.mjs && node test/kept.mjs

import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, says, theirs, until } from "./browser.mjs";
import { APP, FORM, GUARD_MS, person, send, shut } from "./person.mjs";

const at = (path) => fileURLToPath(new URL(path, import.meta.url));
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;
const DECIDES = /^chrome:\/\/password-manager-internals/;
const PLAIN = "https://plain.test";
const SECRET = "sk-kept-by-nobody-0123456789";
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

await proof(async (keep) => {
  const home = keep(await stubHome({ dist: at("../dist"), accounts: "https://accounts.test" }));
  const page = keep(await browser({ windows: true, flags: ["--password-store=basic"] }));
  await page.serve(home.accounts, home.signPage);
  await page.serve(PLAIN, "<!doctype html><form><input><input type=password></form>");
  const { sign, answer } = person(page, KERNEL);

  await page.devtools("Target.createTarget", { url: "chrome://password-manager-internals/", background: true });
  const decides = keep(await theirs(page.address, DECIDES));
  /** How often the browser has said each of these. */
  const said = (...what) => decides.call(DECIDES, (...what) => what.map((of) => document.body.textContent.split(of).length - 1), ...what);
  const [OFFERS, LOOKS, LEFT] = ["Decision: ASK the user", "PasswordManager::ProvisionallySaveForm", "DidNavigateMainFrame: true"];
  /** Types `text` by its keys in the `nth` field of the first `form`. */
  const types = async (where, form, nth, text) => {
    await page.call(where, (form, nth) => document.querySelector(form).querySelectorAll("input:not([type=checkbox])")[nth].focus(), form, nth);
    await page.type(text);
  };

  await page.goto(PLAIN);
  await page.waitFor(/plain\.test/, "the plain page", () => document.querySelector("form") !== null);
  await types(/plain\.test/, "form", 0, "me");
  await types(/plain\.test/, "form", 1, SECRET);
  // As the kernel's own forms end: the form goes, and its page after it.
  await page.call(/plain\.test/, (to) => void (document.querySelector("form").remove(), setTimeout(() => location.assign(to))), `${home.origin}/login`);
  await until("the offer to keep a password", async () => (await said(OFFERS))[0] === 1);
  console.log("ok  this browser offers to keep a password");

  await page.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await page.call(KERNEL, click, "button", "Sign in");
  await sign();
  for (const [kind, typed] of [["api_key", ["OpenAI", SECRET, "api.openai.com"]], ["bundle", ["Sign-in", "password", SECRET]]]) {
    await page.waitFor(APP, "the thread view", () => document.querySelector(".composer textarea") !== null);
    await page.call(APP, click, "button", "Add a credential");
    await page.waitFor(KERNEL, "the secret form", says, FORM, "Add a credential");
    await page.call(KERNEL, (kind) => {
      const of = document.querySelector("dialog.form select");
      of.value = kind;
      of.dispatchEvent(new Event("change"));
    }, kind);
    const [offered, looked] = await said(OFFERS, LOOKS);
    for (const [nth, text] of typed.entries()) await types(KERNEL, "dialog.form", nth, text);
    const { nodes } = await page.devtools("Accessibility.getFullAXTree", {});
    const [heard] = nodes.filter(({ role, name }) => role?.value === "textbox" && name?.value === "Secret");
    assert.equal(heard.value.value, "•".repeat(SECRET.length), "a screen reader hears how long it is, and nothing of it");
    const [, looks, left] = await said(OFFERS, LOOKS, LEFT);
    assert.ok(looks > looked, "the browser looked at what was typed");
    await page.call(KERNEL, send, GUARD_MS);
    await answer("Store this credential", "Sign");
    await sign();
    await page.waitFor(KERNEL, "the stored notice", says, FORM, "Stored");
    // It decides as the page is left, and as the next one is there: the form's own for the account's, and that one for the form's again.
    await until("the browser's word on both pages", async () => (await said(LEFT))[0] >= left + 2);
    await sleep(500);
    assert.deepEqual(await said(OFFERS), [offered], `no offer to keep what a credential of the kind ${kind} holds`);
    await page.call(KERNEL, shut, GUARD_MS);
    console.log(`ok  it offers to keep nothing of a credential of the kind ${kind}, and a screen reader hears that its secret is hidden`);
  }
}, 120_000);
