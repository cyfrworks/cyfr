// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The `devices` case of boot.sh: ADMITS and REFUSES, who are signed in at the
// home of CELL by the two cookies on standard input and have no device there
// yet, and the device the account of each lists.
//
//   node tests/release-boot/devices.mjs CELL ADMITS REFUSES < COOKIES

import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";

import { confirmCard, deviceOf, greetDevice, letsIn, newDevice, refuseDevice } from "../browser/device.mjs";
import { passkeyAnswers } from "../lib/home.mjs";
import { Cell } from "./fixture.mjs";

const [folder, ...names] = process.argv.slice(2);
const cell = new Cell(folder);
const cookies = readFileSync(0, "utf8").trim().split(" ");
/** Who `name` is here: their session, their account's device and how that says hello. */
const [admits, refuses] = names.map((name, nth) => {
  const [session, account] = [cell.session(cookies[nth]), cell.account(name)];
  const { home } = session;
  const device = deviceOf(account);
  const greets = () => greetDevice(device, { identifier: account.identifier, base: home.origin, upgrades: () => home.upgrade("/device/websocket") });
  /** Has it say hello and wait, until their passkey signs on it that it is let in, and answers its channel and what was signed. */
  const comesIn = async () => {
    const { channel, outcome } = greets();
    const { waits, request } = await letsIn(channel, (request) => passkeyAnswers(account, request));
    const came = await outcome;
    assert.ok(waits && came.channel, `a device its person let in does not stand: ${came.code} ${JSON.stringify(came.refused)}`);
    return { channel: came.channel, request };
  };
  return { session, home, device, greets, comesIn };
});

/** Holds a device that is out to asking its person nothing where they are signed in, and to being let back in where it is. */
async function isOut({ session, greets, comesIn }) {
  const out = greets();
  await out.channel.waits;
  assert.deepEqual((await session.call("pairing.waiting", {})).waiting.devices, []);
  out.channel.close();
  const { channel, request } = await comesIn();
  assert.equal(request.removed, true);
  channel.close();
}

// One its person refuses is told so where it waits, and waits on as one that is out.
const waits = refuses.greets();
const { waited, refused: answered } = await refuseDevice(refuses.session, refuses.device);
assert.deepEqual([waited.name, answered], [refuses.device.name, { device: refuses.device.kid }]);
for (const until = Date.now() + 30_000; waits.channel.told.length < 2; await new Promise((resolve) => setTimeout(resolve, 50))) assert.ok(Date.now() < until, "a device that was refused is not told so");
assert.match(waits.channel.told[1], /^This device was removed here, /);
// It gets nothing while it waits: what it asks the home ends its channel.
assert.equal((await waits.channel.intent("athanor.get")).error.class, "closed");
assert.equal(await waits.channel.closed, 4401);
await isOut(refuses);

const { session, home, device, comesIn } = admits;
const change = { label: "signed on a device" };

const { channel, request } = await comesIn();
assert.deepEqual([request.audience, request.removed], [home.origin, undefined]);

// The person asks for a change where they are signed in, and signs for it on the device.
const idem = randomUUID();
const asks = (confirmation) => session.call("channel.create", change, { idem, confirmation });
const { card } = await asks().then(() => assert.fail("a change is made that nobody signed for"), (why) => why.rejection);
// An answer that is well made, by a key the account does not list.
const stranger = { ...newDevice(), kid: device.kid };
const wrong = await confirmCard(channel, stranger, card, { home: home.origin });
assert.equal(wrong.error?.class, "unauthenticated", "another key's signature is taken");
const { shown, settled } = await confirmCard(channel, device, card, { home: home.origin });
assert.deepEqual([shown.kind, settled.card, settled.verdict], ["fresh_confirmation", card, "sign"]);
assert.ok((await asks(card)).created);

// One the device asks for itself is signed for on it too, and is done once it names the card.
const own = await channel.intent("channel.create", { label: "asked for on a device" });
assert.equal(own.error?.class, "confirmation_required");
assert.ok((await confirmCard(channel, device, own.error.card, { home: home.origin })).settled);
assert.ok((await channel.intent("channel.create", { label: "asked for on a device" }, { confirmation: own.error.card })).result.created);

// Removed, its channel ends, and what is asked over it from then on is told so.
await session.confirmed("pairing.remove", { device: device.kid });
assert.equal(await channel.closed, 4403);
assert.equal((await channel.intent("athanor.get")).error.class, "closed");
await isOut(admits);
