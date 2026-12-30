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
// no account, makes one, and is told to wait on the way.

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

import { Home } from "../lib/home.mjs";
import { beginAccount, closeAccount, confirmHere, finishAccount, passkeys, readLog, refusedPasskey, sessionCookie, signIn, whileUnreachable } from "./account.mjs";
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
const browser = await launchBrowser("chromium", proxy);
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
  // The stand-in limits nobody, so one acceptance of the terms is refused here
  // as cyfr.run refuses one too many: in the registry's envelope, with the wait.
  const accepts = [];
  await desk.route("**/v1/legal/accept", (route) => {
    accepts.push(Date.now());
    if (accepts.length > 1) return route.continue();
    const body = JSON.stringify({ errors: [{ code: "RATE_LIMITED", message: "rate limit exceeded" }] });
    return route.fulfill({ status: 429, contentType: "application/json", headers: { "Retry-After": "4" }, body });
  });
  // The service's own name for itself has the port the homes read it at.
  const { directory: serves } = JSON.parse((await askHome(directory, "/account/config.json")).body);
  const begun = await beginAccount(desk, theirs, { directory: { origin: serves }, name: "newcomer", secrets });
  assert.equal(begun.section, "show-code", begun.error);
  const told = await finishAccount(desk, theirs, begun);
  assert.deepEqual([told.section, told.error], ["working", "Too many tries. Try again in 4 seconds."]);
  const again = desk.locator("#retry");
  assert.equal(await again.getAttribute("aria-disabled"), "true");
  await again.click({ force: true });
  assert.equal(accepts.length, 1, "a press before the time is over asks nothing");
  await desk.locator("#working-error", { hasText: "You can try again now." }).waitFor({ timeout: 15_000 });
  await again.click();
  await desk.locator("#done:not([hidden])").waitFor({ timeout: 15_000 });
  assert.equal(accepts.length, 2);
  assert.ok(accepts[1] - accepts[0] >= 4_000, `asked again after ${accepts[1] - accepts[0]} ms`);
  await newcomer.close();
  step("somebody told to wait at a sign-up reads for how long, and goes on once it is over");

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
