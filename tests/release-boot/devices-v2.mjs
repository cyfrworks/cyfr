// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The `devices` case of boot-v2.sh: ADMITS and REFUSES, who are signed in at the
// home of CELL by the two cookies on standard input and have no device there
// yet, and the device the account of each lists.
//
//   node tests/release-boot/devices-v2.mjs CELL ADMITS REFUSES < COOKIES

import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";

import { confirmCard, deviceOf, greetDevice, newDevice, readmitDevice, settleDevice } from "../browser/device.mjs";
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
  return { session, home, device, greets };
});

/** Holds a device to being let in by nothing, until its person signs for it. */
async function isOut({ session, device, greets }) {
  const out = await greets().outcome;
  assert.equal(out.code, 4401);
  assert.ok(out.refused.message);
  await readmitDevice(session, device);
  const { channel } = await greets().outcome;
  assert.ok(channel, "a device its person let back in does not stand");
  channel.close();
}

// One its person refuses is told so where it waits, and stays out.
const waits = refuses.greets();
assert.deepEqual((await settleDevice(refuses.session, refuses.device, "refuse")).refused, { device: refuses.device.kid });
const refused = await waits.outcome;
assert.equal(refused.code, 4401);
assert.ok(refused.refused.message);
await isOut(refuses);

const { session, home, device, greets } = admits;
const change = { label: "signed on a device" };

const first = greets();
const { waited, admitted } = await settleDevice(session, device, "admit");
assert.deepEqual([waited.name, admitted], [device.name, { device: device.kid }]);
const { channel } = await first.outcome;
assert.ok(channel, "the device its person let in does not stand");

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
