// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The pairing proof, run in the Playwright image by run.sh, whose
// steps README.md says:
//
//   node proof.mjs OUT_DIR PAGES POLL_MS
//
// The device is one this process is (../browser/device.mjs): it speaks to each
// home over the channel devices have, through the front browsers come by, and
// its person lets it in on their account's page.

import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

import { Home } from "../lib/home.mjs";
import { createAccount, letsInHere, passkeys, passkeysPage, readLog, recoveryPage, sessionCookie, setUp, signIn } from "../browser/account.mjs";
import { confirmCard, connectDevice, greetDevice, letsIn, newDevice } from "../browser/device.mjs";
import { ask as asks, homeOf, launchBrowser, readHomes, redact, routedNamed, sleep, startProxy } from "../browser/lib.mjs";

const [outDir, pages, poll] = process.argv.slice(2);
const POLL_MS = Number(poll);
/** What reading one account's log and telling whoever it ends may take, on a machine that has other work. */
const READ_MS = 5_000;

const { homes, routed } = readHomes();
const [X, Y, DIR] = [homeOf(homes, "x.test"), homeOf(homes, "y.test"), { ...routedNamed(routed, "directory"), origin: pages }];
/** Every recovery code, its secret, the setup tokens and each session's cookie. */
const secrets = [];
const ask = (request, options) => asks(request, { outDir, timeoutMs: 120_000, refuseError: true, ...options });
const step = (what) => console.log(`ok  ${what}`);

async function sessionOf(page, home) {
  const cookie = await sessionCookie(page, home);
  assert.ok(cookie, "the browser holds no session's cookie");
  secrets.push(cookie);
  return new Home({ origin: home.origin, port: home.port }).session(cookie);
}
/** How each device of theirs stands at a home, by its key. */
const standing = async (session) => Object.fromEntries((await session.call("session.list", {})).listed.devices.map(({ device, state }) => [device, state]));

async function main(browser, proxyPort) {
  const [laptopKeys, phoneKeys, newKeys] = [passkeys(), passkeys(), passkeys()];
  const opens = async () => (await browser.newContext()).newPage();
  const [laptop, phone, fresh] = [await opens(), await opens(), await opens()];

  // account
  const made = await createAccount(laptop, laptopKeys, { directory: DIR, name: "pair-a", secrets });
  assert.deepEqual([made.section, made.error], ["done", null]);
  const { identifier, code: recovery } = made.code;
  const setsUp = async (home) => {
    const { token } = await ask({ op: "setup_token", cell: home.name }, { secret: true });
    secrets.push(token);
    const came = await setUp(laptop, laptopKeys, home, token);
    assert.equal(came.landed, true, came.error);
    return sessionOf(laptop, home);
  };
  const [atX, atY] = [await setsUp(X), await setsUp(Y)];
  const theirs = async () => (await readLog(DIR, identifier)).keys.map(({ kid }) => kid);
  const [laptopKid] = await theirs();
  const addsPasskey = async (page, keys, code) => {
    const opened = await recoveryPage(page, keys, { directory: DIR, code, identifier });
    const { done, error } = await opened.addPasskey();
    assert.equal(done, true, error);
  };
  await addsPasskey(phone, phoneKeys, recovery);
  const phoneKid = (await theirs()).find((kid) => kid !== laptopKid);
  step("account: one account with two passkeys sets up two homes, which know nothing of each other");

  // page
  const device = newDevice({ name: "pairing proof device" });
  /** The device as one home knows it: what that calls it, and its certificate, are its own. */
  const [onX, onY] = [{ ...device }, { ...device }];
  const greets = (one, home) => greetDevice(one, { proxyPort, base: home.origin });
  /** The code of its key, as both screens show it. */
  const code = device.kid.slice("sha256:".length, "sha256:".length + 16).replace(/(.{4})(?!$)/g, "$1 ");
  const IS_NEW = "This device is new here. Confirm with your passkey, on this device, to let it in.";
  const IS_OUT = "This device is no longer let in here. Confirm with your passkey, on this device, to let it back in.";
  const IS_RESTORED = "This CYFR was restored. Confirm with your passkey, on this device, to let it back in.";
  /** Has the device say hello to `home`, which tells it that it waits by the words `told`, and its person let it in there, by the passkey of `keys`, on the page it opens in their browser `page`: its channel once it stands, and what was signed. */
  const comesIn = async (one, home, { page, keys }, told) => {
    const { channel, outcome } = greets(one, home);
    let signed;
    const { waits } = await letsIn(channel, async (request) => {
      const { what, facts, answer, error } = await letsInHere(page, keys, { directory: DIR, request });
      assert.ok(answer, `it was not signed for: ${error}`);
      const title = told === IS_OUT ? "Let this removed computer back in?" : "Let this computer in?";
      assert.deepEqual([what, facts], [title, [["CYFR", home.origin], ["Code", code]]], "the page says another thing than which computer, and where");
      return (signed = answer);
    });
    assert.equal(waits, told);
    const { channel: stands, code: closed, refused } = await outcome;
    assert.ok(stands, `a device its person let in does not stand: ${closed} ${JSON.stringify(refused)}`);
    return { channel: stands, signed };
  };
  const byPhone = { page: phone, keys: phoneKeys };
  const { head } = await readLog(DIR, identifier);
  const { channel: chX, signed } = await comesIn(onX, X, byPhone, IS_NEW);
  assert.deepEqual([await standing(atX), await standing(atY)], [{ [device.kid]: "admitted" }, {}], "what one home keeps, another knows");
  const passedOn = greets(onY, Y);
  await letsIn(passedOn.channel, async () => signed);
  const { code: closed, refused } = await passedOn.outcome;
  // It is to come again and ask anew.
  assert.deepEqual([closed, refused?.message.endsWith("Confirm with your passkey again."), await standing(atY)], [4408, true, {}], "what was signed for one home lets a device in at another");
  const { channel: chY } = await comesIn(onY, Y, byPhone, IS_NEW);
  assert.equal((await readLog(DIR, identifier)).head, head, "a computer that is let in changes the account");
  step("page: a device waits at each home until its person lets it in there, by a passkey at their account's page, and the account knows nothing of it");

  // device_confirm
  const [change, idem] = [{ label: "pairing-proof" }, randomUUID()];
  const creates = (confirmation) => atX.call("channel.create", change, { idem, confirmation });
  const { card } = await creates().then(() => assert.fail("a change is made that nobody signed for"), (why) => why.rejection);
  const stranger = await confirmCard(chX, { ...newDevice(), kid: device.kid }, card, { home: X.origin });
  assert.equal(stranger.error?.class, "unauthenticated", "another key's signature is taken");
  // It is x.test's to sign for, and y.test shows the same device nothing of it.
  const elsewhere = await confirmCard(chY, onY, card, { home: Y.origin });
  assert.deepEqual([elsewhere.shown, elsewhere.error?.class], [null, "not_found"], "another home shows the card, or tells of it");
  const { shown, settled } = await confirmCard(chX, onX, card, { home: X.origin });
  assert.deepEqual([shown.kind, settled?.verdict], ["fresh_confirmation", "sign"]);
  secrets.push((await creates(card)).created.token);
  assert.equal((await atX.call("channel.list", {})).channels.channels.length, 1);
  step(`device_confirm: a change asked for in the browser ("${shown.title}") is signed for on the device, and made once`);

  // renewal
  const before = onX.certificate;
  await sleep(1_100);
  const renewed = await Promise.race([chX.renew(), chX.closed.then((code) => ({ code })), sleep(30_000).then(() => ({ code: "no answer" }))]);
  assert.ok(renewed.certificate, `its certificate is not renewed: ${renewed.code}`);
  assert.ok(renewed.certificate.expires_at > before.expires_at);
  assert.equal(renewed.certificate.client_id, before.client_id);
  assert.equal((await chX.intent("athanor.get")).ok, true);
  step("renewal: its certificate is renewed on its open channel, which goes on");

  // remove_passkey
  const closes = async (channel, since, what) => {
    const code = await Promise.race([channel.closed, sleep(since + POLL_MS + READ_MS - Date.now()).then(() => "open")]);
    assert.equal(code, 4403, `${what}'s channel is ${code} ${POLL_MS + READ_MS} ms after`);
    return Date.now() - since;
  };
  const own = await passkeysPage(laptop, laptopKeys, { directory: DIR, identifier });
  const { done, error } = await own.removeKey(phoneKid);
  assert.equal(done, true, error);
  const since = Date.now();
  const took = await Promise.all([closes(chX, since, "x.test"), closes(chY, since, "y.test")]);
  assert.deepEqual([await standing(atX), await standing(atY)], [{ [device.kid]: "removed" }, { [device.kid]: "removed" }]);
  step(`remove_passkey: the passkey that let it in gone from the account, both homes end its channel, ${took.join(" and ")} ms after, though nobody tells them, and the sessions of the other go on`);

  // back
  const { channel: chBack } = await comesIn(onX, X, { page: laptop, keys: laptopKeys }, IS_OUT);
  assert.deepEqual([await standing(atX), await standing(atY)], [{ [device.kid]: "admitted" }, { [device.kid]: "removed" }]);
  step("back: it is let back in by another passkey of theirs, at the one home that they sign for");

  // replace
  const replacing = await recoveryPage(laptop, laptopKeys, { directory: DIR, code: recovery, identifier });
  const replaced = await replacing.replace(secrets);
  assert.equal(replaced.done, true, replaced.error);
  const ended = await closes(chBack, Date.now(), "x.test");
  await addsPasskey(fresh, newKeys, replaced.code.code);
  const byNew = { page: fresh, keys: newKeys };
  const { channel: chAnew } = await comesIn(onX, X, byNew, IS_OUT);
  // What was read before ends nothing that came after it.
  assert.equal(await Promise.race([chAnew.closed, sleep(POLL_MS + READ_MS).then(() => "open")]), "open", "a device that was let back in is ended for what was read before");
  step(`replace: everything of the account replaced ends its channel ${ended} ms after, and it comes back by the passkey they have since, with nobody's help`);

  // restore
  const log = await readLog(DIR, identifier);
  const { declared } = await ask({ op: "restore", cell: "x" });
  assert.match(declared, /^[a-z2-7]{16}:rst_/);
  assert.equal((await connectDevice(onX, { proxyPort, base: X.origin })).code, 4401, "a certificate from before the restore is taken");
  assert.equal((await signIn(fresh, newKeys, X)).landed, true);
  const anew = await sessionOf(fresh, X);
  assert.deepEqual(await standing(anew), { [device.kid]: "suspended" });
  (await comesIn(onX, X, byNew, IS_RESTORED)).channel.close();
  assert.deepEqual(await standing(anew), { [device.kid]: "admitted" });
  assert.equal((await readLog(DIR, identifier)).head, log.head, "a restore of one home changes the account");
  step("restore: a home put back from a backup lets in no device from before it: that waits until its person signs for it, once, and the account is not touched");
}

let proxy, browser;
try {
  proxy = await startProxy({ homes, routed });
  browser = await launchBrowser("chromium", proxy);
  await main(browser, proxy.address().port);
} catch (failed) {
  console.error(redact(failed.stack ?? String(failed), secrets));
  for (const page of (browser?.contexts() ?? []).flatMap((context) => context.pages())) {
    const text = await page.locator("body").innerText({ timeout: 2_000 }).catch(() => "unread");
    console.error(`  at ${page.url().replace(/#.*/, "#…")}: ${JSON.stringify(redact(text, secrets).slice(0, 2_000))}`);
  }
  process.exitCode = 1;
} finally {
  await browser?.close();
  proxy?.close();
}
process.exit();
