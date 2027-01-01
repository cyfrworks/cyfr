// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The pairing proof, run in the Playwright image by run.sh, whose
// steps README.md says:
//
//   node proof.mjs OUT_DIR PAGES POLL_MS
//
// The device is one this process is (../browser/device.mjs): its key is added
// to the account at the account's pages, and it speaks to each home over the
// channel devices have, through the front browsers come by.

import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

import { Home } from "../lib/home.mjs";
import { addDevice, createAccount, devicesPage, letsInHere, passkeys, readLog, sessionCookie, setUp, signIn } from "../browser/account.mjs";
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
const why = (refused) => refused.rejection?.reason ?? refused.message;

async function main(browser, proxyPort) {
  const keys = passkeys();
  const page = await (await browser.newContext()).newPage();

  // account
  const made = await createAccount(page, keys, { directory: DIR, name: "pair-a", secrets });
  assert.deepEqual([made.section, made.error], ["done", null]);
  const { identifier } = made.code;
  const setsUp = async (home) => {
    const { token } = await ask({ op: "setup_token", cell: home.name }, { secret: true });
    secrets.push(token);
    const came = await setUp(page, keys, home, token);
    assert.equal(came.landed, true, came.error);
    return sessionOf(page, home);
  };
  const [atX, atY] = [await setsUp(X), await setsUp(Y)];
  step("account: one account sets up two homes, which know nothing of each other");

  // page
  const device = newDevice({ name: "pairing proof device" });
  /** The device as one home knows it: what that calls it, and its certificate, are its own. */
  const [onX, onY] = [{ ...device }, { ...device }];
  const greets = (one, home) => greetDevice(one, { identifier, proxyPort, base: home.origin });
  const lists = async () => (await readLog(DIR, identifier)).keys.some((key) => key.kid === device.kid && key.kind === "device");
  /** The code of its key, as both screens show it. */
  const code = device.kid.slice("sha256:".length, "sha256:".length + 16).replace(/(.{4})(?!$)/g, "$1 ");
  /** Has its person let the device that waits in at `home`, on the page it opens in their browser, and answers its channel once it stands. */
  const comesIn = async ({ channel, outcome }, home, title = "Let this computer in?") => {
    await letsIn(channel, async (request) => {
      const { what, facts, answer, error } = await letsInHere(page, keys, { directory: DIR, request });
      assert.ok(answer, `it was not signed for: ${error}`);
      assert.deepEqual([what, facts], [title, [["CYFR", home.origin], ["Code", code]]], "the page says another thing than which computer, and where");
      return answer;
    });
    const { channel: stands, code: closed, refused } = await outcome;
    assert.ok(stands, `a device its person let in does not stand: ${closed} ${JSON.stringify(refused)}`);
    return stands;
  };
  const unlisted = await greets(onX, X).outcome;
  assert.equal(unlisted.code, 4401, `a device the account does not list is heard: ${JSON.stringify(unlisted.log)}`);
  const added = await addDevice(page, keys, { directory: DIR, device });
  assert.deepEqual([added.section, added.error, added.signed.account, added.signed.entry.key.kid, added.written, await lists()], ["signed", null, identifier, device.kid, 200, true]);
  const again = await addDevice(page, keys, { directory: DIR, device });
  assert.deepEqual([again.section, Object.keys(again.signed), again.signed.proof.identifier], ["signed", ["proof"], identifier], "of a key that the account lists the passkey signs that it was used");
  const [waitsAtX, waitsAtY] = [greets(onX, X), greets(onY, Y)];
  const chX = await comesIn(waitsAtX, X);
  assert.deepEqual([await standing(atX), await standing(atY)], [{ [device.kid]: "admitted" }, {}]);
  const waiting = (await atY.call("pairing.waiting", {})).waiting.devices;
  assert.deepEqual(waiting.map((one) => [one.device, one.name]), [[device.kid, device.name]], "what was signed for one home lets a device in at another");
  const chY = await comesIn(waitsAtY, Y);
  step("page: a device whose key their passkey signed for at the account's page waits at each home until its person lets it in there, by a passkey");

  // device_confirm
  const [change, idem] = [{ label: "pairing-proof" }, randomUUID()];
  const creates = (confirmation) => atX.call("channel.create", change, { idem, confirmation });
  const { card } = await creates().then(() => assert.fail("a change is made that nobody signed for"), (refused) => refused.rejection);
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

  // remove_key
  const removes = async () => {
    const devices = await devicesPage(page, keys, { directory: DIR, identifier });
    const { done, error } = await devices.removeKey(device.kid);
    assert.equal(done, true, error);
    return Date.now();
  };
  const closes = async (channel, since, what) => {
    const code = await Promise.race([channel.closed, sleep(since + POLL_MS + READ_MS - Date.now()).then(() => "open")]);
    assert.equal(code, 4403, `${what}'s channel is ${code} ${POLL_MS + READ_MS} ms after`);
    return Date.now() - since;
  };
  const since = await removes();
  const took = await Promise.all([closes(chX, since, "x.test"), closes(chY, since, "y.test")]);
  /** When x.test last read the account, and again every POLL_MS from then. */
  const read = since + took[0];
  assert.deepEqual([await standing(atX), await standing(atY)], [{ [device.kid]: "removed" }, { [device.kid]: "removed" }]);
  assert.equal((await greets(onX, X).outcome).code, 4401);
  step(`remove_key: its key gone from the account, both homes end its channel, ${took.join(" and ")} ms after, though nobody tells them`);

  // back. A home that reads the account again says of a key that is listed
  // again that its device may ask, and it stays out.
  assert.equal((await addDevice(page, keys, { directory: DIR, device })).written, 200);
  const relisted = Date.now();
  /** Has the device say hello to X, which its person is asked nothing of, and lets it back in only once they sign for it there. */
  const comesBack = async (session, was) => {
    const back = greets(onX, X);
    await back.channel.waits;
    assert.equal((await standing(session))[device.kid], was, "a device that is out is let in because the account lists it");
    assert.deepEqual((await session.call("pairing.waiting", {})).waiting.devices, [], "a device that is out asks its person where they are signed in");
    return comesIn(back, X, was === "key_gone" ? "Let this removed computer back in?" : undefined);
  };
  const chBack = await comesBack(atX, "key_gone");
  // Nobody says hello at y.test, which reads the account at its own time.
  while ((await standing(atY))[device.kid] === "removed" && Date.now() - relisted < POLL_MS + READ_MS) await sleep(500);
  assert.deepEqual([await standing(atX), await standing(atY)], [{ [device.kid]: "admitted" }, { [device.kid]: "key_gone" }]);
  step("back: listed again, it may ask at both homes and is let in nowhere by that, and then at the one that its person signs for");

  // readd. Both entries land between two readings of x.test's, so it begins
  // right after one, and the channel that is open yet says that none came.
  const elapsed = (Date.now() - read) % POLL_MS;
  await sleep(POLL_MS - elapsed + 1_000);
  const taken = await removes();
  assert.equal((await addDevice(page, keys, { directory: DIR, device })).written, 200);
  const listed = Date.now();
  assert.deepEqual([(await readLog(DIR, identifier)).kinds.slice(-2), await lists()], [["remove_key", "add_key"], true]);
  assert.equal(await Promise.race([chBack.closed, sleep(0).then(() => "open")]), "open", `x.test read the account within the ${listed - taken} ms its key was gone for`);
  const ended = await closes(chBack, listed, "x.test");
  const chAgain = await comesBack(atX, "key_gone");
  assert.equal((await standing(atX))[device.kid], "admitted");
  // The next reading is of the log that was read, and ends nothing.
  assert.equal(await Promise.race([chAgain.closed, sleep(POLL_MS + READ_MS).then(() => "open")]), "open", "a device that was let back in is ended for what was read before");
  step(`readd: its key gone for ${listed - taken} ms between two readings ends its channel ${ended} ms after, and it is out until its person signs for it again`);

  // restore
  const log = await readLog(DIR, identifier);
  const { declared } = await ask({ op: "restore", cell: "x" });
  assert.match(declared, /^[a-z2-7]{16}:rst_/);
  assert.equal((await connectDevice(onX, { proxyPort, base: X.origin })).code, 4401, "a certificate from before the restore is taken");
  assert.equal(await atX.call("athanor.get", {}).then(() => undefined, why), "not_signed_in");
  assert.equal((await readLog(DIR, identifier)).head, log.head, "a restore of one home changes the account");
  assert.equal((await signIn(page, keys, X)).landed, true);
  const anew = await sessionOf(page, X);
  assert.deepEqual([await standing(anew), await standing(atY)], [{ [device.kid]: "suspended" }, { [device.kid]: "key_gone" }]);
  (await comesBack(anew, "suspended")).close();
  step("restore: a home put back from a backup lets in no session and no device from before it: that waits until its person signs for it, and neither the account nor the other home is touched");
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
