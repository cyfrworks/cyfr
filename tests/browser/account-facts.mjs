// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The account's pages in front of a home, driven in Chromium as the proofs
// drive them (account.mjs), for run.sh:
//
//   node account-facts.mjs HOST SIGN-IN.json OUT
//
// A person of the home HOST, whose passkey SIGN-IN.json has (fixture.mjs
// `account`), signs in; signs in the same tab for a change they ask for, and has
// it done once; asks for one whose passkey is refused, and nothing is done;
// is not let in while the account service answers nobody, and is after; and is
// let in no more once their account is closed for good. Somebody else, who has
// no account, makes one, and a second recovery code for it, and is told to wait
// at each; and makes a key to publish with, and ends it.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

import { Home } from "../lib/home.mjs";
import { beginAccount, closeAccount, confirmHere, finishAccount, passkeys, readLog, readShownCode, refusedPasskey, sessionCookie, signIn, whileUnreachable } from "./account.mjs";
import { ask as asks, askHome, homeOf, launchBrowser, readHomes, redact, routedNamed, startProxy } from "./lib.mjs";

const [host, file, outDir] = process.argv.slice(2);
const { credential } = JSON.parse(readFileSync(file, "utf8"));
// The account the passkey is of, as its authenticator keeps it.
const identifier = `per_${Buffer.from(credential.userHandle, "base64").toString("hex")}`;
const secrets = [credential.privateKey];
const ask = (request) => asks(request, { outDir, timeoutMs: 60_000, refuseError: true });
const step = (what) => console.log(`ok  ${what}`);

const { homes, routed } = readHomes();
const home = homeOf(homes, host);
const proxy = await startProxy({ homes: [home], routed });
// It puts aside a page that is left and shows it again as it was, as a person's
// own does, where Playwright's settings would have it loaded anew.
const browser = await launchBrowser("chromium", proxy, { ignoreDefaultArgs: ["--disable-back-forward-cache"] });
try {
  const context = await browser.newContext();
  const [page, keys] = [await context.newPage(), passkeys([credential])];
  const came = await signIn(page, keys, home);
  assert.deepEqual([came.landed, came.error], [true, null]);
  const cookie = await sessionCookie(page, home);
  secrets.push(cookie);
  step(`the browser is let in, asked to "${came.what}"`);

  const client = new Home({ origin: home.origin, port: home.port });
  const session = client.session(cookie);
  const change = ["channel.create", { label: "signed in this tab" }];
  const done = await confirmHere(page, keys, home, session, ...change);
  assert.deepEqual([done.confirmed, Object.keys(done.answer ?? {})], [true, ["created"]], done.error);
  secrets.push(done.answer.created.token);
  const chats = async () => (await session.call("channel.list", {})).channels.channels.map(({ label }) => label);
  assert.deepEqual(await chats(), ["signed in this tab"]);
  step(`a change is signed for in the tab that asked for it, which was asked to "${done.what}", and is done once`);

  const nobodys = await context.browser().newContext();
  const refused = await refusedPasskey(await nobodys.newPage(), passkeys(), home);
  assert.deepEqual([refused.atOnce, refused.stays, refused.carries, refused.recover], [true, true, true, "enter"]);
  const unsigned = await confirmHere(await nobodys.newPage(), passkeys(), home, session, "channel.create", { label: "never signed" });
  assert.deepEqual([unsigned.confirmed, await chats()], [false, ["signed in this tab"]]);
  await nobodys.close();
  step("a browser with no passkey of the account's signs for nothing, and is offered the ways on");

  const directory = routedNamed(routed, "directory");
  const fresh = async () => {
    const other = await browser.newContext();
    try {
      return await signIn(await other.newPage(), keys, home, { timeoutMs: 15_000 }).catch((why) => ({ landed: false, error: why.message }));
    } finally {
      await other.close();
    }
  };
  const down = await whileUnreachable(ask, fresh);
  assert.equal(down.landed, false);
  assert.equal((await fresh()).landed, true);
  step("nobody signs in while the account service answers nobody, and they do once it does");

  const newcomer = await browser.newContext();
  const [desk, theirs] = [await newcomer.newPage(), passkeys()];
  // The stand-in limits nobody, so the first request at each of these is refused
  // here as cyfr.run refuses one too many, with the wait, and the rest go on.
  const WAIT_S = 8;
  const limited = async (path, body) => {
    const asked = [];
    await desk.route(path, (route) => {
      asked.push(Date.now());
      if (asked.length > 1) return route.continue();
      return route.fulfill({ status: 429, contentType: "application/json", headers: { "Retry-After": String(WAIT_S) }, body: JSON.stringify(body) });
    });
    return asked;
  };
  const again = desk.locator("#retry");
  const over = async (error) => {
    await desk.locator(error, { hasText: "You can try again now." }).waitFor({ timeout: 15_000 });
    await again.click();
  };
  // The service's own name for itself has the port the homes read it at.
  const { directory: serves } = JSON.parse((await askHome(directory, "/account/config.json")).body);
  const accepts = await limited("**/v1/legal/accept", { errors: [{ code: "RATE_LIMITED", message: "rate limit exceeded" }] });
  const begun = await beginAccount(desk, theirs, { directory: { origin: serves }, name: "newcomer", secrets });
  assert.equal(begun.section, "show-code", begun.error);
  const told = await finishAccount(desk, theirs, begun);
  assert.deepEqual([told.section, told.error], ["working", `Too many tries. Try again in ${WAIT_S} seconds.`]);
  assert.equal(await again.getAttribute("aria-disabled"), "true");
  await desk.reload();
  await desk.locator("#resume-code").fill(begun.code.code);
  await desk.locator("#resume-continue").click();
  await desk.locator("#working-error", { hasText: /^Too many tries\. Try again in [1-8] seconds?\.$/ }).waitFor({ timeout: 15_000 });
  await again.click({ force: true });
  assert.equal(accepts.length, 1, "nothing is asked before the time is over");
  await over("#working-error");
  await desk.locator("#done:not([hidden])").waitFor({ timeout: 15_000 });
  assert.deepEqual([accepts.length, accepts[1] - accepts[0] >= WAIT_S * 1_000], [2, true], `asked again after ${accepts[1] - accepts[0]} ms`);
  step("somebody told to wait at a sign-up reads for how long, in the page loaded again too, and goes on once it is over");

  const recovers = async (code) => {
    await desk.goto("about:blank");
    await desk.goto(`${serves}/account/recover`);
    await desk.locator("#code-input").fill(code);
    await desk.locator("#enter-code").click();
    await desk.locator("#account:not([hidden])").waitFor({ timeout: 15_000 });
  };
  await recovers(begun.code.code);
  const appends = await limited("**/append", { error: "rate_limited", retry_after: WAIT_S });
  await desk.locator("#add-code").click();
  const second = await readShownCode(desk, secrets);
  await desk.locator("#saved").click();
  await desk.locator("#code-note", { hasText: "Keep both recovery codes until this is done. The new one may not work yet." }).waitFor({ timeout: 15_000 });
  await desk.locator("#replace").click();
  await desk.locator("#account-error", { hasText: "Try again in" }).waitFor({ timeout: 15_000 });
  assert.equal(await desk.locator("#show-code").isVisible(), false, "no other code is given meanwhile");
  await over("#account-error");
  await desk.locator("#code-note").waitFor({ state: "hidden", timeout: 15_000 });
  assert.equal(appends.length, 2);
  await recovers(second.code);
  step("a recovery code saved while the account service says to wait opens the account once its change is made");

  // A key to publish with: on the page once, and nowhere after.
  await desk.goto(`${serves}/account/publishing`);
  await desk.locator("#open").click();
  await desk.locator("#make:not([hidden])").waitFor({ timeout: 15_000 });
  assert.equal(await desk.locator("#namespace").inputValue(), "newcomer");
  await desk.locator("#label").fill("the proof's CYFR");
  await desk.locator("#make-key").click();
  await desk.locator("#made:not([hidden])").waitFor({ timeout: 15_000 });
  const key = await desk.locator("#key").textContent();
  secrets.push(key);
  assert.match(key, /^cyfr_pt_[a-z2-7]{52}$/);
  const holds = async (page) => (await page.evaluate(() => document.documentElement.outerHTML + JSON.stringify({ ...localStorage, ...sessionStorage }) + location.href)).includes(key);
  assert.equal(await holds(desk), true);
  // Left and gone back to: the page the browser put aside, without the key.
  await desk.evaluate(() => (window.asLeft = true));
  await desk.goto(`${serves}/account/new`);
  // Playwright's own `goBack` waits for a page that is loaded, which this one is not.
  await desk.evaluate(() => history.back()).catch(() => {});
  await desk.waitForFunction(() => window.asLeft === true, null, { timeout: 15_000 });
  assert.equal(await holds(desk), false);
  const listed = desk.locator("#keys li");
  await listed.waitFor({ timeout: 15_000 });
  assert.match(await listed.textContent(), /^the proof's CYFR, for @newcomer, made .*, never used/);
  assert.equal(await holds(desk), false);
  await listed.getByRole("button", { name: "End" }).click();
  await listed.locator("button.danger").click();
  await desk.locator("#no-keys:not([hidden])").waitFor({ timeout: 15_000 });
  await newcomer.close();
  step("a key to publish with is shown once, is gone from the page the browser put aside when it was left, and is ended there");

  await closeAccount(ask, identifier);
  assert.equal((await readLog(directory, identifier)).status, 410);
  const gone = await fresh();
  assert.deepEqual([gone.landed, gone.reason], [false, "account_unknown"], gone.error);
  step("an account that was closed is let in no more");
} catch (why) {
  console.error(redact(why.stack, secrets));
  process.exitCode = 1;
} finally {
  await browser.close();
  proxy.close();
}
