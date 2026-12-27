// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The handle proof on V2, run in the Playwright image by run-v2.sh, whose steps
// README.md says:
//
//   node proof-v2.mjs OUT_DIR PAGES
//
// PAGES is the real cyfr.run. What it keeps is read as anyone reads it, over
// its own addresses, and what a home knows by the session its person has there.

import assert from "node:assert/strict";

import { Home } from "../lib/home.mjs";
import { beginAccount, confirmHere, createAccount, finishAccount, passkeys, readLog, sessionCookie, setUp, signIn } from "../browser/account.mjs";
import { ask as asks, askHome, homeOf, launchBrowser, readHomes, redact, routedNamed, startProxy } from "../browser/lib.mjs";

const [outDir, pages] = process.argv.slice(2);
const { homes, routed } = readHomes();
const [A, B, REG] = [homeOf(homes, "a.test"), homeOf(homes, "b.test"), { ...routedNamed(routed, "directory"), origin: pages }];
/** Every recovery code, its secret, the setup tokens and each session's cookie. */
const secrets = [];
const ask = (request, options) => asks(request, { outDir, timeoutMs: 60_000, refuseError: true, ...options });
const step = (what) => console.log(`ok  ${what}`);

async function sessionOf(page, home) {
  const cookie = await sessionCookie(page, home);
  assert.ok(cookie, "the browser holds no session's cookie");
  secrets.push(cookie);
  return new Home({ origin: home.origin, port: home.port }).session(cookie);
}
/** Who cyfr.run says has `name`, or nobody. */
async function holderOf(name) {
  const { status, body } = await askHome(REG, `/v1/handles/${name}`);
  if (status === 404) return undefined;
  assert.equal(status, 200, body);
  const { registry, handle, identifier, directory } = JSON.parse(body);
  assert.deepEqual([registry, handle, directory], [REG.host, name, REG.origin]);
  return identifier;
}
const who = async (session) => (await session.call("athanor.get", {})).athanor;
const people = async (session) => (await session.call("door.list", { show: "people" })).people.people.map(({ account, administrator }) => [account, administrator]).toSorted();

async function main(browser) {
  const [keys, adminKeys, namelessKeys] = [passkeys(), passkeys(), passkeys()];
  const opens = async () => (await browser.newContext()).newPage();
  const [desk, admin, nameless] = [await opens(), await opens(), await opens()];
  const setsUp = async (page, theirs, home) => {
    const { token } = await ask({ op: "setup_token", cell: home.name }, { secret: true });
    secrets.push(token);
    const came = await setUp(page, theirs, home, token);
    assert.deepEqual([came.what, came.landed], [`Sign in to ${home.origin}`, true], came.error);
    return sessionOf(page, home);
  };

  // claim
  assert.equal(await holderOf("proof"), undefined);
  const made = await createAccount(desk, keys, { directory: REG, name: "proof", secrets });
  assert.deepEqual([made.section, made.error], ["done", null]);
  const { identifier } = made.code;
  assert.equal(await holderOf("proof"), identifier);
  const log = await readLog(REG, identifier);
  assert.deepEqual([log.status, log.kinds, log.keys.map(({ kind }) => kind), log.recovery], [200, ["genesis", "add_key"], ["passkey"], 1]);
  step("claim: @proof is made at cyfr.run's pages, whose log has its genesis and its passkey, and names its account");

  // setup
  const atA = await setsUp(desk, keys, A);
  assert.equal((await who(atA)).administrator, true);
  assert.deepEqual(await people(atA), [[identifier, true]]);
  step("setup: its person sets a home up by it, which reads the account at cyfr.run itself");

  // collision
  const begun = await beginAccount(nameless, namelessKeys, { directory: REG, name: "me", secrets });
  assert.equal(begun.section, "show-code", begun.error);
  const theirs = await createAccount(admin, adminKeys, { directory: REG, name: "me", secrets });
  assert.deepEqual([theirs.section, theirs.error], ["done", null]);
  const unnamed = await finishAccount(nameless, namelessKeys, begun);
  assert.equal(unnamed.section, "rename", unnamed.error);
  assert.equal(await holderOf("me"), theirs.code.identifier);
  assert.deepEqual((await readLog(REG, unnamed.code.identifier)).kinds, ["genesis", "add_key"]);
  step("collision: of two who choose one name the first to send it has it, and the other has an account that goes by none");

  // allow
  const atB = await setsUp(admin, adminKeys, B);
  const elsewhere = await opens();
  const synced = passkeys(await keys.list());
  const refused = await signIn(elsewhere, synced, B);
  assert.deepEqual([refused.landed, refused.reason], [false, "not_admitted"]);
  for (const account of [await holderOf("proof"), unnamed.code.identifier]) {
    // Signed for with the administrator's own passkey, on the account's page.
    const { confirmed, error } = await confirmHere(admin, adminKeys, B, atB, "door.allow", { account });
    assert.equal(confirmed, true, error);
  }
  step("allow: a home that does not know an account lets it in nowhere, until its administrator allows whoever the name is of");

  // sign_in
  const came = await signIn(elsewhere, synced, B);
  assert.deepEqual([came.what, came.landed], [`Sign in to ${B.origin}`, true], came.error);
  const there = await sessionOf(elsewhere, B);
  const [here, me] = [await who(atA), await who(there)];
  assert.equal(me.administrator, false);
  assert.notEqual(me.person, here.person);
  assert.equal((await signIn(nameless, namelessKeys, B)).landed, true);
  assert.deepEqual(await people(atB), [[theirs.code.identifier, true], [identifier, false], [unnamed.code.identifier, false]].toSorted());
  assert.deepEqual(await people(atA), [[identifier, true]]);
  step("sign_in: the same passkey, synced to another browser, signs them in there with no address typed, and so does that of an account with no name");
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
