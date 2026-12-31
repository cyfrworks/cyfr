// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// What a session's cookie is to each browser at each home of a run
// (run.sh):
//
//   node home-facts.mjs COOKIES.json     { "HOST": ["COOKIE", ...], ... }
//
// A browser with a cookie a home set opens that home: its page mounts the
// application, over a socket the home keeps. One with none, and one with
// another home's, is offered sign-in and mounts nothing. No script reads the
// cookie, and no request took it to a home that did not set it.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

import { BROWSERS, SESSION_COOKIE, crossedCookies, homeOf, launchBrowser, readHomes, signedIn, startProxy } from "./lib.mjs";

const WITHIN = 20_000;
const held = JSON.parse(readFileSync(process.argv[2], "utf8"));
const { homes, routed } = readHomes();
/** `home`'s page as `context` is shown it, once it is one of the two it may be: `"application"` or `"sign-in"`. */
async function shows(context, home) {
  const page = await context.newPage();
  page.setDefaultTimeout(WITHIN);
  const open = () => page.goto(`${home.origin}/`);
  try {
    await open();
  } catch (error) {
    if (!error.message.includes("net::ERR_NETWORK_CHANGED")) throw error;
    await open();
  }
  const [application, button] = [page.locator("iframe[src^='/_app/']"), page.getByRole("main").getByRole("button", { name: "Sign in", exact: true })];
  await application.or(button).first().waitFor({ state: "visible" });
  const is = (await application.count()) > 0 ? "application" : "sign-in";
  assert.notEqual(is === "application", await button.isVisible(), "it is one of the two");
  assert.equal(await page.evaluate(() => document.cookie), "", "a script reads a cookie");
  await page.close();
  return is;
}

async function meets(name) {
  const proxy = await startProxy({ homes, routed });
  let browser;
  try {
    browser = await launchBrowser(name, proxy);
    for (const home of homes) {
      const nobody = await browser.newContext();
      assert.equal(await shows(nobody, home), "sign-in", `${home.host} opens to nobody`);
      await nobody.close();
      for (const [host, cookies] of Object.entries(held)) {
        for (const cookie of cookies) {
          const context = await signedIn(browser, home.origin, cookie);
          const own = host === home.host;
          assert.equal(await shows(context, home), own ? "application" : "sign-in", `${home.host} by a cookie of ${host}`);
          await context.close();
        }
      }
    }
    // One browser signed in at every home at once keeps each cookie to its own.
    const everywhere = await browser.newContext();
    for (const home of homes) await everywhere.addCookies([{ ...SESSION_COOKIE, value: held[home.host][0], url: home.origin, httpOnly: true, secure: true }]);
    const mark = proxy.seen.length;
    for (const home of homes) assert.equal(await shows(everywhere, home), "application", `${home.host} beside the others`);
    for (const { host, cookies } of proxy.seen.slice(mark)) {
      for (const [, value] of cookies ?? []) assert.ok(held[host]?.includes(value), `a cookie of another home went to ${host}`);
    }
    assert.deepEqual(crossedCookies(proxy.seen), [], "a cookie one home set went to another");
    return browser.version();
  } finally {
    try {
      await browser?.close();
    } finally {
      proxy.close();
    }
  }
}

assert.ok(homes.length > 1 && homes.every(({ host }) => held[homeOf(homes, host).host]?.length > 0), "there are homes to go to, and a cookie of each");
const met = await Promise.allSettled(BROWSERS.map(meets));
BROWSERS.forEach((name, at) => {
  const { status, value, reason } = met[at];
  console.log(status === "fulfilled" ? `${name} ${value}: let in by each home's own cookie, and by no other` : `${name}: ${reason.stack}`);
});
process.exit(met.some(({ status }) => status !== "fulfilled") ? 1 : 0);
