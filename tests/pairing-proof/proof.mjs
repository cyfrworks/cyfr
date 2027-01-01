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
import { addDevice, confirmHere, createAccount, devicesPage, passkeys, readLog, sessionCookie, setUp, signIn } from "../browser/account.mjs";
import { confirmCard, connectDevice, greetDevice, newDevice, settleDevice } from "../browser/device.mjs";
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
  const unlisted = await greets(onX, X).outcome;
  assert.equal(unlisted.code, 4401, `a device the account does not list is heard: ${JSON.stringify(unlisted.log)}`);
  const added = await addDevice(page, keys, { directory: DIR, device });
  assert.deepEqual([added.section, added.error, added.signed.account, added.signed.entry.key.kid, added.written, await lists()], ["signed", null, identifier, device.kid, 200, true]);
  const again = await addDevice(page, keys, { directory: DIR, device });
  assert.deepEqual([again.section, Object.keys(again.signed), again.signed.proof.identifier], ["signed", ["proof"], identifier], "of a key that the account lists the passkey signs that it was used");
  const [waitsAtX, waitsAtY] = [greets(onX, X), greets(onY, Y)];
  const { waited, admitted } = await settleDevice(atX, device, "admit");
  assert.deepEqual([waited.name, admitted], [device.name, { device: device.kid }]);
  const { channel: chX } = await waitsAtX.outcome;
  assert.ok(chX, "a device its person let in does not stand");
  assert.deepEqual([await standing(atX), await standing(atY)], [{ [device.kid]: "admitted" }, {}]);
  assert.equal((await atY.call("pairing.waiting", {})).waiting.devices.length, 1, "what one home was told lets a device in at another");
  await settleDevice(atY, device, "admit");
  const { channel: chY } = await waitsAtY.outcome;
  assert.ok(chY, "a device its person let in does not stand");
  step("page: a device whose key their passkey signed for at the account's page waits at each home until its person lets it in there");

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

  // readmit
  assert.equal((await addDevice(page, keys, { directory: DIR, device })).written, 200);
  const listedAgain = await greets(onX, X).outcome;
  assert.equal(listedAgain.code, 4401, "a device that was removed is let in because the account lists it again");
  /** Has its person sign for letting it back in at X, which nothing does unsigned. */
  const readmits = async (session) => {
    const { what, facts, confirmed, answer, error } = await confirmHere(page, keys, X, session, "pairing.readmit", { device: device.kid });
    assert.equal(confirmed, true, `it was not signed for: ${error}`);
    assert.equal(what, "Let this device back in", "it is let back in and nobody signed");
    assert.ok(facts.some(([, ...lines]) => lines.includes(device.kid)), `the page does not say which device: ${JSON.stringify(facts)}`);
    assert.deepEqual(answer.readmitted, { device: device.kid });
  };
  await readmits(atX);
  const { channel: chBack } = await greets(onX, X).outcome;
  assert.ok(chBack, "a device its person let back in does not stand");
  assert.deepEqual([await standing(atX), await standing(atY)], [{ [device.kid]: "admitted" }, { [device.kid]: "removed" }]);
  step("readmit: listed again, it is let in nowhere by that, and at the one home whose person signs for it");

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
  assert.equal((await standing(atX))[device.kid], "removed");
  assert.equal((await greets(onX, X).outcome).code, 4401, "a device whose key was removed is let in because the account lists it again");
  await readmits(atX);
  const { channel: chAgain } = await greets(onX, X).outcome;
  assert.ok(chAgain, "a device its person let back in does not stand");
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
  assert.deepEqual([await standing(anew), await standing(atY)], [{ [device.kid]: "suspended" }, { [device.kid]: "removed" }]);
  // Its key is listed, so it waits there, which nobody's word unsigned ends.
  const waitsAnew = greets(onX, X);
  const toldTo = async () => {
    for (const until = Date.now() + READ_MS; Date.now() < until; await sleep(50)) if (waitsAnew.channel.log.some(({ type }) => type === "waits")) return "waits";
    return waitsAnew.channel.log;
  };
  assert.equal(await toldTo(), "waits", "a device that a restore put out does not wait for its person");
  assert.deepEqual((await anew.call("pairing.waiting", {})).waiting.devices, [], "a device that a restore put out is let in as a new one is");
  await readmits(anew);
  const { channel: chLast } = await waitsAnew.outcome;
  assert.ok(chLast, "a device its person let back in after a restore does not stand");
  chLast.close();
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
