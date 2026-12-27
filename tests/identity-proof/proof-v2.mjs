// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The identity proof on V2, run in the Playwright image by run-v2.sh, whose
// steps README.md says:
//
//   node proof-v2.mjs OUT_DIR PAGES POLL_MS FRESHNESS_MS
//
// The person has three browsers, each with passkeys of its own: the laptop's,
// the phone's and a new device's. The account's pages are driven as a person
// drives them (../browser/account.mjs), and the home is asked what it holds by
// the session each browser was given (../lib/home.mjs). That a session ended is
// heard on a socket it has open, so nothing asks again and again.

import assert from "node:assert/strict";

import { Home } from "../lib/home.mjs";
import { closeAccount, createAccount, devicesPage, passkeys, readLog, recoveryPage, refusedPasskey, sessionCookie, setUp, signIn, whileUnreachable } from "../browser/account.mjs";
import { ask as asks, askHome, homeOf, launchBrowser, readHomes, redact, routedNamed, sleep, startProxy } from "../browser/lib.mjs";

const [outDir, pages, ...times] = process.argv.slice(2);
const [POLL_MS, FRESHNESS_MS] = times.map(Number);
/** What reading one account's log and telling whoever it ends may take, on a machine that has other work. */
const READ_MS = 5_000;
const NAME = "identity-a";

const { homes, routed } = readHomes();
const [A, DIR] = [homeOf(homes, "a.test"), { ...routedNamed(routed, "directory"), origin: pages }];
/** Every recovery code, its secret, the setup token and each session's cookie. */
const secrets = [];
const ask = (request, options) => asks(request, { outDir, timeoutMs: 60_000, refuseError: true, ...options });
const step = (what) => console.log(`ok  ${what}`);

/** The session the browser `page` was given, asked as the page would. */
const client = new Home({ origin: A.origin, port: A.port });
async function sessionOf(page) {
  const cookie = await sessionCookie(page, A);
  assert.ok(cookie, "the browser holds no session's cookie");
  if (!secrets.includes(cookie)) secrets.push(cookie);
  return client.session(cookie);
}
const listed = async (session) => (await session.call("session.list", {})).listed.sessions;
/** Why `session` is not answered, or nothing. */
const why = (session) => session.call("athanor.get", {}).then(() => undefined, (refused) => refused.rejection?.reason ?? refused.message);
const keysOf = (log, kind) => log.keys.filter((key) => key.kind === kind).map((key) => key.kid);

/** How long after `since` the socket `sync` was told its session is over, which `most` ms bound. */
async function endsWithin(sync, since, most, what) {
  const over = await Promise.race([sync.over, sleep(since + most - Date.now()).then(() => undefined)]);
  assert.ok(over, `${what} goes on ${most} ms after`);
  assert.ok(over.revoked, `${what} was told nothing of why it is over`);
  return Date.now() - since;
}

/** How many of the secrets the page's storage or address has, or a request the proxy saw since `mark`. */
async function leaks(page, proxy, mark) {
  const stored = await page.evaluate(() => JSON.stringify([{ ...localStorage }, { ...sessionStorage }, location.href]));
  const requests = proxy.seen.slice(mark).map(({ url, referer, body }) => `${url} ${referer ?? ""} ${body ?? ""}`).join("\n");
  return secrets.filter((secret) => secret && (stored.includes(secret) || requests.includes(secret))).length;
}

/**
 * The account's name, as the registry answers it to the account's pages. They
 * hold it to be of the registry's own host, as every registry says it, and the
 * stand-in (../registry-stand-in/) says it with the port it happens to be at.
 */
async function nameOf(route) {
  const { status, body } = await askHome(DIR, new URL(route.request().url()).pathname);
  const answer = JSON.parse(body);
  if (status === 200) answer.registry = DIR.host;
  await route.fulfill({ status, contentType: "application/json", body: JSON.stringify(answer) });
}

async function main(browser, proxy) {
  const [laptopKeys, phoneKeys, newKeys] = [passkeys(), passkeys(), passkeys()];
  const opens = async () => {
    const context = await browser.newContext();
    await context.route((url) => url.host === new URL(pages).host && /^\/v1\/identities\/[^/]+\/handle$/.test(url.pathname), nameOf);
    return context.newPage();
  };
  const [laptop, phone, fresh] = [await opens(), await opens(), await opens()];

  // account
  const mark = proxy.seen.length;
  const made = await createAccount(laptop, laptopKeys, { directory: DIR, name: NAME, secrets });
  assert.deepEqual([made.section, made.error], ["done", null]);
  const { identifier } = made.code;
  const log = await readLog(DIR, identifier);
  assert.deepEqual([log.status, log.kinds, log.recovery], [200, ["genesis", "add_key"], 1]);
  const [laptopKid] = keysOf(log, "passkey");
  const handle = await askHome(DIR, `/v1/handles/${NAME}`);
  // The home reads the directory at the address it was told, which is where accounts say they are.
  const { identifier: named, directory } = JSON.parse(handle.body);
  assert.deepEqual([handle.status, named, new URL(directory).hostname], [200, identifier, DIR.host]);
  const [credential, ...more] = await laptopKeys.list();
  assert.deepEqual([credential.rpId, more.length], [DIR.host, 0]);
  assert.equal(`per_${Buffer.from(credential.userHandle, "base64").toString("hex")}`, identifier);
  assert.equal(await leaks(laptop, proxy, mark), 0, "the recovery code is somewhere it can be read again");
  step(`account: @${NAME} is made at the account's pages, its passkey is the account's, and its recovery code is kept by nobody`);

  // sign_in
  const { token } = await ask({ op: "setup_token" }, { secret: true });
  secrets.push(token);
  const came = await setUp(laptop, laptopKeys, A, token);
  assert.deepEqual([came.what, came.landed, came.error], [`Sign in to ${A.origin}`, true, null]);
  const onLaptop = await sessionOf(laptop);
  const { athanor: me } = await onLaptop.call("athanor.get", {});
  assert.equal(me.administrator, true);
  const { people } = (await onLaptop.call("door.list", { show: "people" })).people;
  assert.deepEqual(people.map(({ person, account }) => [person, account]), [[me.person, identifier]]);
  const [here, ...others] = await listed(onLaptop);
  assert.deepEqual([here.address, here.here, others.length], [A.origin, true, 0]);
  const again = await setUp(await opens(), laptopKeys, A, token);
  assert.deepEqual([again.landed, again.reason], [false, "setup_closed"]);
  step("sign_in: they set the home up by signing in with it, administer it, and the setup link is good once");

  // refused_passkey
  const refused = await refusedPasskey(await opens(), passkeys(), A);
  assert.deepEqual(refused, { error: "The passkey was not used. Try again.", atOnce: true, offered: true, carries: true, recover: "enter" });
  step("refused_passkey: a browser with no passkey of the account's is offered its recovery code and a new passkey, for the same request");

  // second_code
  const first = await recoveryPage(laptop, laptopKeys, { directory: DIR, code: made.code.code, identifier });
  const added = await first.addCode(secrets);
  assert.deepEqual([added.done, added.code?.identifier], [true, identifier], added.error);
  assert.notEqual(added.code.code, made.code.code);
  const two = await readLog(DIR, identifier);
  assert.deepEqual([two.kinds.at(-1), two.recovery], ["add_recovery", 2]);
  const second = await recoveryPage(phone, phoneKeys, { directory: DIR, code: added.code.code, identifier });
  assert.equal(second.opened.section, "account");
  step("second_code: the account has another recovery code, which opens its page as the first does");

  // remove_key
  assert.equal((await second.addPasskey()).done, true);
  const phoneKid = keysOf(await readLog(DIR, identifier), "passkey").find((kid) => kid !== laptopKid);
  assert.equal((await signIn(phone, phoneKeys, A)).landed, true);
  const onPhone = await sessionOf(phone);
  assert.equal((await onPhone.call("athanor.get", {})).athanor.person, me.person);
  assert.equal((await listed(onLaptop)).length, 2);
  const [phoneSync, laptopSync] = [await onPhone.sync(), await onLaptop.sync()];
  const devices = await devicesPage(laptop, laptopKeys, { directory: DIR, identifier });
  assert.equal((await devices.removeKey(phoneKid)).done, true);
  const gone = await endsWithin(phoneSync, Date.now(), POLL_MS + READ_MS, "the phone's session");
  assert.equal(await why(onPhone), "not_signed_in");
  assert.deepEqual((await listed(onLaptop)).map((one) => one.here), [true]);
  step(`remove_key: a passkey taken from the account ends what it had opened ${gone} ms after, though nobody signs in, and the other's session goes on`);

  // recover
  const replacing = await recoveryPage(laptop, laptopKeys, { directory: DIR, code: added.code.code, identifier });
  const replaced = await replacing.replace(secrets);
  assert.deepEqual([replaced.done, replaced.code?.identifier], [true, identifier], replaced.error);
  const out = await endsWithin(laptopSync, Date.now(), POLL_MS + READ_MS, "the laptop's session");
  const bare = await readLog(DIR, identifier);
  assert.deepEqual([bare.kinds.at(-1), bare.keys, bare.recovery], ["recover", [], 1]);
  const stale = await recoveryPage(fresh, newKeys, { directory: DIR, code: made.code.code, identifier });
  assert.notEqual(stale.opened.section, "account");
  const third = await recoveryPage(fresh, newKeys, { directory: DIR, code: replaced.code.code, identifier });
  assert.equal((await third.addPasskey()).done, true);
  assert.equal((await signIn(laptop, laptopKeys, A)).landed, false);
  assert.equal((await signIn(fresh, newKeys, A)).landed, true);
  const onFresh = await sessionOf(fresh);
  const { athanor: still } = await onFresh.call("athanor.get", {});
  assert.deepEqual([still.person, still.athanor, still.administrator], [me.person, me.athanor, true]);
  assert.equal((await listed(onFresh)).length, 1);
  step(`recover: replacing everything ends every session ${out} ms after, the codes and passkeys from before open nothing, and a new passkey is let in as the same person`);

  // directory_down: the account was read as they signed in, and every poll
  // since, so what it is believed for begins at the last of those.
  const freshSync = await onFresh.sync();
  const down = Date.now();
  const heldFor = await whileUnreachable(ask, async () => {
    const unread = await signIn(await opens(), newKeys, A, { timeoutMs: 10_000 }).catch(() => ({ landed: false }));
    assert.equal(unread.landed, false, "somebody signs in by an account nobody can read");
    let paused;
    for (const until = down + FRESHNESS_MS + POLL_MS + READ_MS; Date.now() < until && !paused; await sleep(100)) paused = await why(onFresh);
    assert.equal(paused, "directory_unread", "a person whose account nobody can read goes on");
    return Date.now() - down;
  });
  assert.ok(heldFor >= FRESHNESS_MS - POLL_MS - READ_MS, `they were paused ${heldFor} ms after, which is before the account was too old to believe`);
  const back = Date.now();
  while ((await why(onFresh)) !== undefined) {
    assert.ok(Date.now() - back < POLL_MS + READ_MS, "a person whose account is read again is paused still");
    await sleep(100);
  }
  assert.equal(await Promise.race([freshSync.over, sleep(0).then(() => "open")]), "open", "a pause ended their session");
  step(`directory_down: with the directory down nobody signs in, whoever is here is paused ${heldFor} ms after, and goes on in the same session once it answers`);

  // gone
  await closeAccount(ask, identifier);
  const closed = await readLog(DIR, identifier);
  assert.deepEqual([closed.status, closed.error], [410, "gone"]);
  const last = await signIn(await opens(), newKeys, A);
  assert.deepEqual([last.landed, last.reason], [false, "account_unknown"]);
  // Whoever is here is held to the keys that were read last, for as long as
  // those are believed.
  const at = Date.now();
  let paused;
  for (const until = at + FRESHNESS_MS + POLL_MS + READ_MS; Date.now() < until && !paused; await sleep(100)) paused = await why(onFresh);
  assert.equal(paused, "directory_unread", "a person whose account was closed goes on");
  step(`gone: an account that is closed for good is let in no more, and whoever is here by it is paused ${Date.now() - at} ms after`);
}

const proxy = await startProxy({ homes, routed, bodies: true });
const browser = await launchBrowser("chromium", proxy);
try {
  await main(browser, proxy);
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
