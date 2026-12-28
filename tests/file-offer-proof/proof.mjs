// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The file-offer proof on V2, run on this machine by run-v2.sh, whose steps
// README.md says:
//
//   node proof-v2.mjs CELL          the steps, whose end it keeps beside CELL
//   node proof-v2.mjs CELL again    what is there once the home opened again
//
// The recipient's calls go over the socket their client has open, and everyone
// else's by the home's door.

import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import { Refused } from "../lib/home.mjs";
import { Cell } from "../release-boot/fixture.mjs";

const [folder, again] = process.argv.slice(2);
const step = (what) => console.log(`ok  ${what}`);
const DAY_MS = 86_400_000;
const sha256 = (bytes) => createHash("sha256").update(bytes).digest("hex");

const cell = new Cell(folder);
const [sender, recipient, other, outsider] = await Promise.all(["sender", "recipient", "other", "outsider"].map((name) => cell.signsIn(name)));
const everyone = [sender, recipient, other, outsider];
const [senderId, recipientId, , outsiderId] = await Promise.all(everyone.map(async (one) => (await one.call("athanor.get", {})).athanor.person));
const [{ thread }] = (await sender.call("shared_thread.list", {})).threads.threads;
const sync = await recipient.sync();
const theirs = (op, args) => sync.call(op, args);

/** Why `does` was refused. */
async function refusedFor(does) {
  try {
    await does();
  } catch (why) {
    if (why instanceof Refused) return why.rejection.reason;
    throw why;
  }
  return assert.fail("nothing refused it");
}
const writes = (one, path, bytes) => one.call("file.write", { path, content: { base64: bytes.toString("base64") } });
/** A whole file, piece by piece. */
async function reads(one, path) {
  const pieces = [];
  for (let from = 0; from !== undefined; ) {
    const { content, next } = (await one.call("file.read", { path, from })).piece;
    pieces.push("text" in content ? Buffer.from(content.text) : Buffer.from(content.base64, "base64"));
    from = next;
  }
  return Buffer.concat(pieces);
}
/** What is in a folder: its files by name with their sizes, and its folders. */
async function lists(one, folder) {
  const { files } = (await one.call("file.list", { folder })).files;
  return files.map(({ file, folder: name }) => (file ? [file.name, file.size] : `${name}`)).toSorted();
}
const used = async (one) => (await one.call("athanor.get", {})).athanor.bytes;
/** The offers somebody sees in the thread, the oldest first. */
const offers = async (one) => (await one.call("file.offers", { thread })).offers.offers.toReversed();
const stands = async (one) => (await offers(one)).map(({ state }) => state);
const kept = join(folder, "file-offer-proof.json");

if (again) {
  const { landed, digest, states } = JSON.parse(readFileSync(kept, "utf8"));
  assert.equal(sha256(await reads(recipient, landed)), digest);
  for (const one of [sender, recipient]) assert.deepEqual(await stands(one), states);
  step("again: the copy that was taken and how each offer ended are there after the home opened again");
  sync.close();
  process.exit();
}

try {
  // V1's three files, of the sizes it has them in.
  const FILES = { "alpha.bin": randomBytes(1_536), "beta.bin": randomBytes(2_560), "gamma.bin": randomBytes(3_584) };
  for (const [name, bytes] of Object.entries(FILES)) await writes(sender, `data/${name}`, bytes);
  const [alpha, beta, gamma] = Object.keys(FILES);
  /** How much somebody keeps more than as this began. */
  const began = new Map(await Promise.all(everyone.map(async (one) => [one, await used(one)])));
  const more = (one) => used(one).then((bytes) => bytes - began.get(one));

  // offered
  const offer = async (...names) => (await sender.call("file.offer", { thread, to: recipientId, files: names.map((name) => `data/${name}`) })).offered;
  const made = {};
  let sum = 0;
  for (const [name, { length }] of Object.entries(FILES)) {
    made[name] = (await offer(name)).offer;
    sum += length;
    assert.deepEqual([await more(sender), await more(recipient)], [sum, 0], "a copy is not its sender's to keep");
  }
  const seen = await offers(sender);
  assert.deepEqual(seen.map(({ offer: id, from, to, files, state }) => ({ id, from, to, files, state })), Object.entries(FILES).map(([name, { length }]) => ({ id: made[name], from: senderId, to: recipientId, files: [{ name, size: length }], state: "offered" })));
  for (const { offered_at, expires_at } of seen) assert.ok(expires_at - offered_at === 7 * DAY_MS && Math.abs(Date.now() - offered_at) < 60_000);
  assert.deepEqual((await theirs("file.offers", { thread })).offers.offers.toReversed(), seen);
  step("offered: each offer is a copy its sender keeps until it ends, for seven days, and its two people see the same of it");

  // outsider
  assert.deepEqual(await offers(other), [], "somebody else in the thread sees an offer");
  assert.equal(await refusedFor(() => offers(outsider)), "not_found");
  for (const one of [other, outsider]) for (const op of ["file.accept", "file.decline", "file.withdraw"]) {
    assert.match(await refusedFor(() => one.call(op, { thread, offer: made[alpha], ...(op === "file.accept" ? { folder: "data/inbox/" } : {}) })), /not_found/, op);
  }
  assert.equal(await refusedFor(() => sender.call("file.offer", { thread, to: outsiderId, files: [`data/${alpha}`] })), "recipient_not_seated");
  assert.equal(await refusedFor(() => sender.call("file.offer", { thread, to: recipientId, files: ["data/nothing"] })), "file_not_found");
  // Whose it is to take, to turn down and to take back.
  assert.match(await refusedFor(() => sender.call("file.accept", { thread, offer: made[alpha], folder: "data/inbox/" })), /not_found/);
  assert.match(await refusedFor(() => theirs("file.withdraw", { thread, offer: made[alpha] })), /not_found/);
  assert.deepEqual(await stands(sender), ["offered", "offered", "offered"]);
  assert.equal(await more(sender), sum);
  step("outsider: nobody else sees an offer or ends it, and none is made to somebody who does not sit there or of what is not there");

  // edited
  const edit = randomBytes(1_024);
  await writes(sender, `data/${alpha}`, edit);
  await sender.call("file.delete", { path: `data/${beta}` });
  const changed = edit.length - FILES[alpha].length - FILES[beta].length;
  assert.equal(await more(sender), sum + changed);
  assert.deepEqual(await offers(recipient), seen);
  step("edited: what becomes of the files after changes nothing of what was offered");

  // withdrawn
  const { withdrawn } = await sender.call("file.withdraw", { thread, offer: made[gamma] });
  assert.equal(withdrawn.offer, made[gamma]);
  assert.deepEqual([await stands(sender), await stands(recipient)], [["offered", "offered", "withdrawn"], ["offered", "offered", "withdrawn"]]);
  assert.equal(await more(sender), sum + changed - FILES[gamma].length);
  assert.equal(await refusedFor(() => theirs("file.accept", { thread, offer: made[gamma], folder: "data/inbox/" })), "offer_withdrawn");
  step("withdrawn: taken back, it is given to nobody, and its sender keeps the copy no more");

  // accepted
  await writes(recipient, "data/inbox/of-my-own.txt", Buffer.from("mine"));
  const { accepted } = await theirs("file.accept", { thread, offer: made[alpha], folder: "data/inbox/" });
  const landed = `data/inbox/${made[alpha]}/${alpha}`;
  assert.deepEqual(accepted, { offer: made[alpha], files: [{ name: alpha, path: landed }] });
  assert.equal(sha256(await reads(recipient, landed)), sha256(FILES[alpha]), "what landed is not what was offered");
  assert.equal(sha256(await reads(sender, `data/${alpha}`)), sha256(edit));
  assert.deepEqual([await more(sender), await more(recipient)], [edit.length - FILES[alpha].length, FILES[alpha].length + 4]);
  // Asked once more, wherever to, it is where it is.
  assert.deepEqual((await theirs("file.accept", { thread, offer: made[alpha], folder: "data/elsewhere/" })).accepted, accepted);
  assert.equal(await more(recipient), FILES[alpha].length + 4);
  assert.equal(await refusedFor(() => reads(sender, landed)), "file_not_found");
  assert.equal(await refusedFor(() => sender.call("file.withdraw", { thread, offer: made[alpha] })), "offer_accepted");
  step("accepted: the copy lands once, beside what was there, as the file was when it was offered, and is its recipient's alone");

  // declined
  assert.equal((await theirs("file.decline", { thread, offer: made[beta] })).declined.offer, made[beta]);
  const states = ["accepted", "declined", "withdrawn"];
  for (const one of [sender, recipient]) assert.deepEqual(await stands(one), states);
  assert.equal(await refusedFor(() => theirs("file.accept", { thread, offer: made[beta], folder: "data/inbox/" })), "offer_declined");
  assert.deepEqual(await lists(recipient, "data/inbox/"), [["of-my-own.txt", 4], `${made[alpha]}`].toSorted());
  step("declined: turned down, nothing of it lands, and it is offered no more");

  // unseated
  const last = await offer(alpha, gamma);
  await sender.call("shared_thread.remove", { thread, person: recipientId });
  assert.equal(await refusedFor(() => theirs("file.accept", { thread, offer: last.offer, folder: "data/inbox/" })), "not_found");
  for (const until = Date.now() + 10_000; (await stands(sender)).at(-1) === "offered"; await new Promise((resolve) => setTimeout(resolve, 50))) assert.ok(Date.now() < until, "an offer to somebody who left goes on");
  assert.equal((await stands(sender)).at(-1), "ended");
  await sender.call("shared_thread.add", { thread, person: recipientId });
  assert.equal(await refusedFor(() => theirs("file.accept", { thread, offer: last.offer, folder: "data/inbox/" })), "offer_ended");
  step("unseated: an offer to somebody who loses their seat ends, and does not begin again with it");

  // storage
  assert.deepEqual(await Promise.all(everyone.map(more)), [changed, FILES[alpha].length + 4, 0, 0]);
  step("storage: in the end each keeps what is theirs: the sender what they changed, the recipient the one copy, and nobody else anything");
  writeFileSync(kept, JSON.stringify({ landed, digest: sha256(FILES[alpha]), states: [...states, "ended"] }));
} finally {
  sync.close();
}
