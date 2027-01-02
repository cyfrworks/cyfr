// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The identity proof, run in the Playwright image by run.sh, whose
// steps README.md says:
//
//   node proof.mjs OUT_DIR PAGES POLL_MS FRESHNESS_MS
//
// The person has three browsers, each with passkeys of its own: the laptop's,
// the phone's and a new computer's. The account's pages are driven as a person
// drives them (../browser/account.mjs), and the home is asked what it holds by
// the session each browser was given (../lib/home.mjs). That a session ended is
// heard on a socket it has open, so nothing asks again and again.

import assert from "node:assert/strict";

import { Home } from "../lib/home.mjs";
import { closeAccount, createAccount, passkeys, passkeysPage, readLog, recoveryPage, refusedPasskey, saysWho, sessionCookie, setUp, signIn, usePasskey, whileUnreachable } from "../browser/account.mjs";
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

/**
 * How long after `since` the home first answered `session` otherwise than
 * `from`, which must be `to` and within `most` ms. The time is the answer's own,
 * taken before anything else is waited for.
 */
async function turnsWithin(session, from, to, since, most, what) {
  for (;;) {
    const answered = await why(session);
    const after = Date.now() - since;
    assert.ok(after <= most, `${what}: ${after} ms after, and ${most} is the most it may take`);
    if (answered !== from) {
      assert.equal(answered, to, what);
      return after;
    }
    await sleep(50);
  }
}

/** How many of the secrets the page's storage or address has, or a request the proxy saw since `mark`. */
async function leaks(page, proxy, mark) {
  const stored = await page.evaluate(() => JSON.stringify([{ ...localStorage }, { ...sessionStorage }, location.href]));
  const requests = proxy.seen.slice(mark).map(({ url, referer, body }) => `${url} ${referer ?? ""} ${body ?? ""}`).join("\n");
  return secrets.filter((secret) => secret && (stored.includes(secret) || requests.includes(secret))).length;
}

/**
 * What a browser brings back to the home from the account's page, for a sign-in
 * the home asked for, and has not been given yet.
 */
async function signsAhead(page, keys) {
  const { read } = await client.post("/auth/sign-in", {});
  const isReturn = (url) => url.origin === A.origin && url.pathname === "/login";
  await page.route(isReturn, (route) => route.fulfill({ contentType: "text/html; charset=utf-8", body: "<!doctype html><title>back</title>" }));
  await page.goto(`${pages}/account/sign#${read.request}`);
  const { returned, error } = await usePasskey(page, keys);
  assert.equal(returned, true, error);
  await page.waitForURL(isReturn);
  return new URL(page.url()).hash.slice(1);
}
/** Gives the home what a browser brought, and answers why it lets nobody in by it, or nothing. */
const brings = (signed) => client.post("/auth/sign-in", { signed }).then(() => undefined, (refused) => refused.rejection?.reason ?? refused.message);

async function main(browser, proxy) {
  const [laptopKeys, phoneKeys, newKeys] = [passkeys(), passkeys(), passkeys()];
  const opens = async () => (await browser.newContext()).newPage();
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

  // app
  const said = await saysWho(laptop, laptopKeys, { directory: DIR });
  assert.deepEqual([said.section, said.error, said.answer?.challenge, said.answer?.identifier], ["signed", null, said.attempt, identifier]);
  assert.equal((await readLog(DIR, identifier)).head, log.head);
  step("app: one signature over the app's number tells it who they are, and changes nothing of their account");

  // refused_passkey
  const refused = await refusedPasskey(await opens(), passkeys(), A);
  assert.deepEqual(refused, { error: "No passkey was used. If you are new to CYFR, get your @name first. If you already have an @name, try again, or use your recovery code.", atOnce: true, stays: true, carries: true, recover: "enter" });
  step("refused_passkey: a browser with no passkey of the account's is offered an @name and its recovery code, for the same request");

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
  const own = await passkeysPage(laptop, laptopKeys, { directory: DIR, identifier });
  assert.equal((await own.removeKey(phoneKid)).done, true);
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

  // directory_down. The account's pages are down with the directory, so what a
  // browser brings is signed before: whether it is let in is the home's to say.
  const [early, late] = [await signsAhead(await opens(), newKeys), await signsAhead(await opens(), newKeys)];
  const freshSync = await onFresh.sync();
  // The account is read as somebody signs in, and by no reading after `down`.
  const read = Date.now();
  assert.equal((await signIn(await opens(), newKeys, A)).landed, true);
  const paused = await whileUnreachable(ask, async () => {
    const down = Date.now();
    assert.equal(await why(onFresh), undefined, "a person is paused though their account was just read");
    assert.equal(await brings(early), undefined, "the keys that were just read are not believed");
    const after = await turnsWithin(onFresh, undefined, "directory_unread", down, FRESHNESS_MS + POLL_MS + READ_MS, "a person whose account nobody can read is paused");
    const believed = down + after - read;
    assert.ok(believed >= FRESHNESS_MS, `they are paused ${believed} ms after their account was read, and it is believed for ${FRESHNESS_MS}`);
    assert.equal(await brings(late), "directory_unread", "somebody is let in by keys that are too old to believe");
    return after;
  });
  await turnsWithin(onFresh, "directory_unread", undefined, Date.now(), POLL_MS + READ_MS, "a person whose account is read again goes on");
  assert.equal(await Promise.race([freshSync.over, sleep(0).then(() => "open")]), "open", "a pause ended their session");
  step(`directory_down: with the directory down a home goes by the keys it read for ${FRESHNESS_MS} ms and no longer: whoever is here is paused ${paused} ms after, nobody is let in from then on, and they go on in the same session once it answers`);

  // gone. The home hears of it by its own reading: nobody signs in until the
  // session is over. The two sign-ins were signed while the account was open.
  const [unheard, heard] = [await signsAhead(await opens(), newKeys), await signsAhead(await opens(), newKeys)];
  assert.equal(await why(onFresh), undefined);
  const closing = Date.now();
  await closeAccount(ask, identifier);
  const closed = await readLog(DIR, identifier);
  assert.deepEqual([closed.status, closed.error], [410, "gone"]);
  const over = await endsWithin(freshSync, closing, POLL_MS + READ_MS, "the session of a closed account");
  assert.equal(await why(onFresh), "not_signed_in");
  await whileUnreachable(ask, async () => {
    assert.equal(await brings(unheard), "directory_unread", "somebody is let in by the keys of a closed account");
    // Of an account that is open the home would go by them yet.
    const since = Date.now() - closing;
    assert.ok(since < FRESHNESS_MS, `the keys were read ${since} ms ago or more, and are too old to believe whoever's they are`);
  });
  assert.equal(await brings(heard), "account_unknown");
  const last = await signIn(await opens(), newKeys, A);
  assert.deepEqual([last.landed, last.reason], [false, "account_unknown"]);
  assert.equal(await why(onFresh), "not_signed_in");
  step(`gone: an account that is closed for good ends what it had opened ${over} ms after, though nobody signs in, and lets nobody in again, not by the keys the home has of it either`);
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
