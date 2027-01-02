// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// A home as Chromium, Firefox and WebKit first meet it, for stack-smoke.sh,
// which runs this in Playwright's own image:
//
//   node scripts/browsers.mjs <the home's name> <the address of what is in front> <the account directory's>
//
// In each engine the kernel document offers sign-in, names its account
// directory, has no frame before anyone signed in, says nothing went wrong
// and hears the home over its socket; and a script somebody puts into the
// document does not run there, though it does in a page of nobody's. What
// the rings hold each other to is Prism's own tests'.

import assert from "node:assert/strict";
import { connect, createServer } from "node:net";

import { chromium, firefox, webkit } from "playwright-core";

import { launch } from "../tests/browser/launch.mjs";

const [host, front, directory] = process.argv.slice(2);
const WITHIN = 20_000;

// Two of the three take a name below localhost for this machine whatever it
// is told, so this machine is what it leads to, and passes it on.
const passes = createServer((here) => {
  const there = connect(443, front);
  here.pipe(there).pipe(here);
  for (const [one, other] of [[here, there], [there, here]]) one.on("error", () => other.destroy());
});
await new Promise((resolve, reject) => passes.once("error", reject).listen(443, "127.0.0.1", resolve));

/** Puts a script into the document there, and answers whether it ran. */
const injected = (page) =>
  page.evaluate(() => {
    const script = document.createElement("script");
    try {
      script.textContent = "window.ran = true";
    } catch {
      // Trusted Types refuse the text already.
    }
    document.documentElement.append(script);
    return window.ran === true;
  });

async function meets(engine) {
  const browser = await launch(engine);
  try {
    const page = await (await browser.newContext({ ignoreHTTPSErrors: true })).newPage();
    page.setDefaultTimeout(WITHIN);
    assert.equal(await injected(page), true, "the control: a script put into a page of nobody's runs");

    const wrong = [];
    page.on("pageerror", (why) => wrong.push(why.message));
    // Firefox asks for an icon nobody named, is refused it by the document's
    // own policy, and says so as if the page had asked.
    const icon = (text) => text.includes("FaviconLoader") && text.includes(`https://${host}/favicon.ico`);
    page.on("console", (said) => said.type() === "error" && !icon(said.text()) && wrong.push(said.text()));
    const heard = page.waitForEvent("websocket", (socket) => new URL(socket.url()).pathname === "/sync").then((socket) => socket.waitForEvent("framereceived"));
    const answer = await page.goto(`https://${host}/`);
    assert.equal(answer.status(), 200);
    assert.match(answer.headers()["content-security-policy"] ?? "", /script-src/);
    await page.getByRole("main").getByRole("button", { name: "Sign in", exact: true }).waitFor();
    await heard;
    assert.equal(await page.getAttribute("html", "data-account-directory"), directory);
    assert.equal(await page.locator("iframe").count(), 0);
    assert.deepEqual(wrong, []);
    assert.equal(await injected(page), false, "a script put into the kernel document runs");
    return browser.version();
  } finally {
    await browser.close();
  }
}

const engines = { chromium, firefox, webkit };
const met = await Promise.allSettled(Object.values(engines).map(meets));
Object.keys(engines).forEach((name, at) => {
  const { status, value, reason } = met[at];
  console.log(status === "fulfilled" ? `${name} ${value}: met` : `${name}: ${reason.stack}`);
  if (status !== "fulfilled") process.exitCode = 1;
});
passes.close();
