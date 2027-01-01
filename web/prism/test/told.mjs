// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Holds what finds the words that a screen reader on Linux is not told
// (`untold.mjs`) to what the desktop app's engine there told of each way to
// lay words out, and to say them of something besides its name
// (`told.json`): whatever that engine left out is found, and
// whatever it told is let be, but for the few that are held to the rule all
// the same (`held`): a `div` is told wherever they stand, and a key that is
// told twice, by its label and by a title that repeats it, is to be told once.
// Every page
// that a proof calls into is looked at so (`browser.mjs`), and here each page
// of the application is opened once with what the stub home has, so that none
// goes unlooked at for want of a proof of its own.
//
//   node build.mjs && node test/told.mjs

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

import { stubHome } from "../kernel/test/stub-home.ts";
import { browser, click, proof, theirs } from "./browser.mjs";
import { APP, person } from "./person.mjs";
import { UntoldError, untold } from "./untold.mjs";

const { cases } = JSON.parse(readFileSync(new URL("./told.json", import.meta.url), "utf8"));
const PAGE = /cases\.test/;
const KERNEL = /^http:\/\/127\.0\.0\.1:\d+\/(login)?(#.*)?$/;

/** In a page: resolves once nothing of it changed for a moment, or after a few seconds of changes. */
const still = () => new Promise((resolve) => {
  const over = () => (seen.disconnect(), resolve());
  let late = setTimeout(over, 400);
  const seen = new MutationObserver(() => (clearTimeout(late), (late = setTimeout(over, 400))));
  seen.observe(document.body, { childList: true, subtree: true, characterData: true, attributes: true });
  setTimeout(over, 5_000);
});

/** In the application: what each of `keys` that is in sight says. */
const labels = (keys) => [...document.querySelectorAll(keys)].filter((made) => made.checkVisibility()).map((made) => made.textContent.trim());

/** In a page: which of its cases hold words that are not told, by their names. */
function found(finds) {
  const untold = new Function(`return (${finds})`)();
  return [...document.querySelectorAll("section")].filter((one) => untold(one).length > 0).map((one) => one.id);
}

await proof(async (keep) => {
  const page = keep(await browser());
  const html = cases.map(({ name, html }) => `<section id="${name}">${html.replaceAll("SAYS", "says")}</section>`).join("");
  await page.serve("https://cases.test", `<!doctype html><title>Cases</title><body>${html}`);
  await page.goto("https://cases.test/");
  await page.waitFor(PAGE, "the cases", (many) => document.querySelectorAll("section").length === many, cases.length);
  const flagged = await page.devtools("Runtime.evaluate", { expression: `(${found})(${JSON.stringify(untold.toString())})`, returnByValue: true });
  assert.deepEqual(flagged.result.value, cases.filter(({ told, held }) => !told || held).map(({ name }) => name));
  assert.ok(cases.filter(({ told }) => !told).length > 30 && cases.filter(({ told, held }) => told && !held).length > 100, "both kinds are among the cases");
  console.log(`ok  of ${cases.length} ways to lay words out or to say them of something, each that the Linux engine leaves out is found, and each that it tells is let be`);

  // A proof that showed such words fails as its page closes, and says which.
  await page.call(PAGE, () => document.body.replaceChildren(document.getElementById("flex-span")));
  // Whoever drives a page that somebody else has open is not held to it.
  const other = await theirs(page.address, PAGE);
  assert.equal(await other.call(PAGE, () => document.querySelector("section").id), "flex-span");
  await other.close();
  const closed = await page.close().then(() => undefined, (why) => why);
  assert.ok(closed instanceof UntoldError, String(closed));
  assert.match(closed.message, /section > div > span: says/);
  console.log("ok  a page that showed such words fails its proof as it closes, and says where they stand");

  // Each page of the application, and each of its settings, with the rows that the stub home has for it: every call into it looks at what stands there.
  const home = keep(await stubHome({ dist: fileURLToPath(new URL("../dist", import.meta.url)) }));
  const app = keep(await browser());
  await app.resize(1440, 900);
  await app.goto(`${home.origin}/login`);
  await app.waitFor(KERNEL, "the sign-in button", () => [...document.querySelectorAll("button")].some((made) => made.textContent === "Sign in" && !made.hidden));
  await app.call(KERNEL, click, "button", "Sign in");
  await person(app, KERNEL).sign();
  await app.waitFor(APP, "the ways to each page", () => document.querySelectorAll(".rail button").length > 3);
  const opens = async (keys, label) => {
    assert.equal(await app.call(APP, click, keys, label), true, label);
    await app.call(APP, still);
    return app.call(APP, () => document.querySelectorAll(".row").length);
  };
  const pages = await app.call(APP, labels, ".rail button");
  let [sections, rows] = [0, 0];
  for (const where of pages) {
    rows += await opens(".rail button", where);
    for (const section of where === "Settings" ? await app.call(APP, labels, ".sections button") : []) {
      rows += await opens(".sections button", section);
      sections++;
    }
    // What one of its rows opens is a page too.
    if (!(await app.call(APP, labels, ".row button")).includes("Details")) continue;
    await app.call(APP, click, ".row button", "Details");
    await app.call(APP, still);
  }
  assert.ok(pages.length >= 4 && sections >= 10 && rows >= 20, `${pages.length} pages, ${sections} settings, ${rows} rows`);
  const unsaid = await app.close().then(() => undefined, (why) => why);
  assert.equal(unsaid, undefined, String(unsaid?.message));
  console.log(`ok  each of the application's ${pages.length} pages and ${sections} settings is opened with its rows, and nothing on them goes untold`);
}, 300_000);
