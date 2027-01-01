// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The join proof, run in the Playwright image by run.sh, whose steps
// README.md says:
//
//   node proof.mjs OUT_DIR PAGES
//
// Each person is a browser with passkeys of their own. The account's pages are
// driven as they are (../browser/account.mjs), and the home is asked at its
// doors, as its own page asks (../lib/home.mjs).

import assert from "node:assert/strict";

import { Home } from "../lib/home.mjs";
import { confirmHere, continueToCyfr, createAccount, join, passkeys, readLog, sessionCookie, setUp } from "../browser/account.mjs";
import { ask as asks, homeOf, launchBrowser, readHomes, redact, routedNamed, startProxy } from "../browser/lib.mjs";

const [outDir, pages] = process.argv.slice(2);
const { homes, routed } = readHomes();
const [H, DIR] = [homeOf(homes, "h.test"), { ...routedNamed(routed, "directory"), origin: pages }];
/** Every recovery code, its secret, the setup token, each invitation's code and each session's cookie. */
const secrets = [];
const ask = (request, options) => asks(request, { outDir, timeoutMs: 60_000, refuseError: true, ...options });
const step = (what) => console.log(`ok  ${what}`);

const client = new Home({ origin: H.origin, port: H.port });
async function sessionOf(page) {
  const cookie = await sessionCookie(page, H);
  assert.ok(cookie, "the browser holds no session's cookie");
  secrets.push(cookie);
  return client.session(cookie);
}
const invitations = async (session) => (await session.call("door.list", { show: "invitations" })).invitations.invitations.map(({ label }) => label);
const people = async (session) => (await session.call("door.list", { show: "people" })).people.people.map(({ account, administrator }) => [account, administrator]);

/**
 * Has somebody who has no account come in at `home` by the `code` of an
 * invitation: the home's request goes to the sign page, whose "Get your @name"
 * takes it on to the page where an account is made, which signs it once there
 * is one and sends the browser back with the answer.
 * That page of the home's is not its client's here: the answer is taken out of
 * its address and posted as a client there posts it.
 */
async function joinsAnew(page, keys, home, code, name) {
  const { read } = await client.post("/auth/invite", {});
  const isReturn = (url) => url.origin === home.origin && url.pathname === "/login";
  await page.route(isReturn, (route) => route.fulfill({ contentType: "text/html; charset=utf-8", body: "<!doctype html><title>back</title>" }));
  await page.goto(`${DIR.origin}/account/sign#${read.request}`);
  await page.locator("#new-link").click();
  const made = await createAccount(page, keys, { name, secrets });
  assert.deepEqual([made.section, made.error], ["done-return", null]);
  const { label, left, error } = await continueToCyfr(page, keys, home);
  assert.equal(left, true, error);
  const answered = await page.evaluate(async (code) => {
    const answer = await fetch("/auth/invite", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ signed: location.hash.slice(1), code }) });
    return { status: answer.status, said: await answer.json() };
  }, code);
  await page.unroute(isReturn);
  assert.equal(answered.status, 200, answered.said.reason);
  return { identifier: made.code.identifier, label };
}

async function main(browser) {
  const [operatorKeys, newcomerKeys, strangerKeys] = [passkeys(), passkeys(), passkeys()];
  const opens = async () => (await browser.newContext()).newPage();
  const [operator, newcomer, stranger] = [await opens(), await opens(), await opens()];

  // operator
  const theirs = await createAccount(operator, operatorKeys, { directory: DIR, name: "join-op", secrets });
  assert.deepEqual([theirs.section, theirs.error], ["done", null]);
  const { token } = await ask({ op: "setup_token" }, { secret: true });
  secrets.push(token);
  const came = await setUp(operator, operatorKeys, H, token);
  assert.equal(came.landed, true, came.error);
  const administers = await sessionOf(operator);
  assert.deepEqual(await people(administers), [[theirs.code.identifier, true]]);
  step("operator: whoever runs the home sets it up by signing in with their own account, and administers it");

  // invited
  const { invited } = await administers.call("invitation.create", { label: "a newcomer" });
  secrets.push(invited.code);
  assert.deepEqual(await invitations(administers), ["a newcomer"]);
  const joined = await joinsAnew(newcomer, newcomerKeys, H, invited.code, "join-b");
  assert.equal(joined.label, `Open ${H.origin}`);
  const log = await readLog(DIR, joined.identifier);
  assert.deepEqual([log.status, log.kinds], [200, ["genesis", "add_key"]]);
  const session = await sessionOf(newcomer);
  const { athanor } = await session.call("athanor.get", {});
  assert.deepEqual([athanor.administrator, athanor.state], [false, "live"]);
  assert.deepEqual((await session.call("session.list", {})).listed.sessions.map((one) => [one.address, one.here]), [[H.origin, true]]);
  const everyone = await people(administers);
  assert.deepEqual(everyone.toSorted(), [[theirs.code.identifier, true], [joined.identifier, false]].toSorted());
  step("invited: somebody with no account makes one at the account's pages, for the home's own request, and is let in under the invitation");

  // spent
  assert.deepEqual(await invitations(administers), []);
  const third = await createAccount(stranger, strangerKeys, { directory: DIR, name: "join-c", secrets });
  assert.equal(third.section, "done", third.error);
  const spent = await join(stranger, strangerKeys, H, invited.code);
  assert.deepEqual([spent.landed, spent.reason], [false, "not_admitted"]);
  assert.equal((await people(administers)).length, 2);
  // It was refused for that alone.
  const { invited: another } = await administers.call("invitation.create", { label: "somebody else" });
  secrets.push(another.code);
  assert.equal((await join(stranger, strangerKeys, H, another.code)).landed, true);
  step("spent: an invitation lets one account in, and the next that brings it is let in by one of its own alone");

  // confirm
  const chats = async () => (await session.call("channel.list", {})).channels.channels.map(({ label }) => label);
  const change = ["channel.create", { label: "join-proof" }];
  const unsigned = await confirmHere(await opens(), passkeys(), H, session, ...change);
  assert.deepEqual([unsigned.confirmed, await chats()], [false, []]);
  const done = await confirmHere(newcomer, newcomerKeys, H, session, ...change);
  assert.equal(done.confirmed, true, `it was not signed for: ${done.error}`);
  assert.ok(done.what, "it is made and nobody signed");
  secrets.push(done.answer.created.token);
  assert.deepEqual(await chats(), ["join-proof"]);
  step(`confirm: a change they ask for waits on their passkey, which the account's page asks for as "${done.what}", and is then made once`);
}

const proxy = await startProxy({ homes, routed });
const browser = await launchBrowser("chromium", proxy);
try {
  await main(browser);
} catch (failed) {
  console.error(redact(failed.stack ?? String(failed), secrets));
  for (const page of browser.contexts().flatMap((context) => context.pages())) {
    const text = await page.locator("body").innerText({ timeout: 2_000 }).catch(() => "unread");
    console.error(`  at ${page.url().replace(/#.*/, "#…")}: ${JSON.stringify(redact(text, secrets).slice(0, 2_000))}`);
  }
  process.exitCode = 1;
} finally {
  await browser.close();
  proxy.close();
}
process.exit();
