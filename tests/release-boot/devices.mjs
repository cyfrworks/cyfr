// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The `devices` case of boot.sh: ADMITS, who is signed in at the home of CELL by
// the cookie on standard input and has no device there yet, the computer that is
// kept beside their account, and ANOTHER, whom the home knows too.
//
//   node tests/release-boot/devices.mjs CELL ADMITS ANOTHER < COOKIE

import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";

import { confirmCard, deviceOf, greetDevice, letsIn, newDevice } from "../browser/device.mjs";
import { passkeyAnswers } from "../lib/home.mjs";
import { Cell } from "./fixture.mjs";

const [folder, ...names] = process.argv.slice(2);
const cell = new Cell(folder);
const session = cell.session(readFileSync(0, "utf8").trim());
const [admits, another] = names.map((name) => cell.account(name));
const { home } = session;
const device = deviceOf(admits);
const greets = () => greetDevice(device, { base: home.origin, upgrades: () => home.upgrade("/device/websocket") });

/** Has the device say hello and wait, until `account`'s passkey signs on it that it is let in: what it was told, what was signed, and what came of it. */
async function signedBy(account) {
  const { channel, outcome } = greets();
  const said = await letsIn(channel, (request) => passkeyAnswers(account, request));
  return { ...said, ...(await outcome) };
}
/** The same by its person's own, which lets it in. */
async function comesIn() {
  const came = await signedBy(admits);
  assert.ok(came.channel, `a device its person let in does not stand: ${came.code} ${JSON.stringify(came.refused)}`);
  return came;
}

// It gets nothing while it waits: what it asks the home ends its channel.
const early = greets();
assert.match(await early.channel.waits, /^This device is new here\./);
assert.equal((await early.channel.intent("athanor.get")).error.class, "closed");
assert.equal(await early.channel.closed, 4401);
assert.deepEqual((await session.call("session.list", {})).listed.devices, []);

const change = { label: "signed on a device" };
const { channel, request } = await comesIn();
assert.deepEqual([request.audience, request.removed], [home.origin, undefined]);

// The person asks for a change where they are signed in, and signs for it on the device.
const idem = randomUUID();
const asks = (confirmation) => session.call("channel.create", change, { idem, confirmation });
const { card } = await asks().then(() => assert.fail("a change is made that nobody signed for"), (why) => why.rejection);
// An answer that is well made, by a key that is not the device's.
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

// It is out until its person signs for it: nobody else's passkey lets it in, for them or for its person.
const theirs = await signedBy(another);
assert.match(theirs.waits, /^This device is no longer let in here\./);
assert.deepEqual([theirs.code, theirs.refused?.class], [4401, "unauthenticated"], "somebody else's passkey lets a person's device in");
const back = await comesIn();
assert.equal(back.request.removed, true);
back.channel.close();
