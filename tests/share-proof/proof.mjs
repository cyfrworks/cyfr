// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The share proof, run on this machine by run.sh, whose steps
// README.md says:
//
//   node proof.mjs CELL ASKED
//
// ASKED is what the world outside was asked. The runs are those of the approval
// proof (../approval-proof/runs.mjs).

import assert from "node:assert/strict";

import { HOST, MODELS, Runner, facts, keysOf, refusedFor, world } from "../approval-proof/runs.mjs";
import { endsInTime } from "../lib/home.mjs";
import { Cell } from "../release-boot/fixture.mjs";

const [folder, asked] = process.argv.slice(2);
const step = (what) => console.log(`ok  ${what}`);
/** A cap is of one day, UTC's, and so is what this proof counts against one. */
const DAY_MS = 86_400_000;
const left = DAY_MS - (Date.now() % DAY_MS);
if (left < 120_000) {
  console.log(`it waits ${Math.ceil(left / 1000)} s for another day, so that no count begins anew in the middle`);
  await new Promise((resolve) => setTimeout(resolve, left + 1_000));
}

const cell = new Cell(folder);
const admin = await cell.signsIn("admin");
const KEYS = keysOf("shared", "other", "beas");
const called = world(asked, KEYS);
const runners = [];
const personOf = async (session) => (await session.call("athanor.get", {})).athanor.person;
const shares = async (session) => (await session.call("share.list", {})).shares;
const uses = async (share) => (await admin.call("share.list", { share })).uses.uses;
/** Has somebody take back the one thing they always allow. */
async function forgets({ session }) {
  const [{ answer }, ...more] = (await session.call("system.answers", {})).answers.answers;
  assert.equal(more.length, 0);
  await session.call("system.forget", { answer });
}
/** What a run is told once the credential its card named is not its person's to use any more, and what one is told whose person has none that fits. */
const NONE = "No credential you can use fits this request.";
const NEEDS = `${NONE} It needs one for GET at ${HOST}, sent as authorization: Bearer {}. Add one under Settings → Credentials, or replace yours there.`;
/** What a run is told of a use past a cap, which is nobody's no. The reagent passes on what was said and not of what kind it is. */
const USED_UP = "This was already used as often as its owner allows per day.";
/** One use more of `runner`'s, and again, is refused for the cap, asks nobody, sends nothing and counts nothing. */
async function isPast(runner, share) {
  const before = await uses(share);
  for (const again of [false, true]) {
    const { card, why } = await runner.runs();
    assert.deepEqual({ card, why }, { card: undefined, why: USED_UP }, again ? "asked again" : "asked once");
    assert.deepEqual([called(), await uses(share)], [[], before]);
  }
}

try {
  // people
  const ana = await Runner.of(await cell.joins("ana", admin.cookie));
  runners.push(ana);
  const theirs = await cell.accountOf("bea");
  await assert.rejects(cell.signsIn("bea"), /not_admitted/);
  await admin.call("door.allow", { account: theirs.identifier, seen: 0 });
  const bea = await Runner.of(await cell.signsIn("bea"));
  runners.push(bea);
  const [adminId, anaId, beaId] = await Promise.all([admin, ana.session, bea.session].map(personOf));
  step("people: one comes in by an invitation and one because the door allows their account, and nobody before it does");

  // stored
  const stores = async (name, key, more = {}) => (await admin.stores({ name, fields: { value: KEYS[key] }, destination: MODELS, provider: "openai.com", ...more })).entry;
  const everywhere = await stores("Anywhere", "other", { destination: { ...MODELS, paths: [] } });
  const shown = await stores("Shown to code", "other", { disclosable: true });
  const key = await stores("Shared key", "shared");
  const everyone = { everyone: {} };
  for (const [subject, reason] of [[everywhere, "credential_unbounded"], [shown, "credential_disclosable"]]) {
    assert.equal(await refusedFor(() => admin.confirmed("share.create", { subject, audience: everyone })), reason);
  }
  for (const entry of [everywhere, shown]) await admin.call("vault.revoke", { entry });
  step("stored: a key that may be sent anywhere, or shown to code, is not one to share");

  // shared
  const caps = { each_person: 2, everyone: 3 };
  assert.equal(await refusedFor(() => admin.call("share.create", { subject: key, audience: everyone, caps })), "confirmation_required");
  const { share } = (await admin.confirmed("share.create", { subject: key, audience: everyone, caps })).shared;
  const mine = { share, subject: key, audience: everyone, caps, state: "live", used_today: 0 };
  assert.deepEqual(await shares(admin), { yours: [mine], offered: [], more: false });
  const offered = [{ share, name: "Shared key", kind: "api_key", hosts: MODELS.hosts, owner: adminId }];
  for (const { session } of [ana, bea]) {
    assert.deepEqual(await shares(session), { yours: [], offered, more: false });
    assert.deepEqual((await session.call("vault.list", {})).entries.entries, []);
    // It is its owner's to change and to end, and theirs to see the use of.
    for (const [op, args] of [["share.revoke", { share }], ["share.list", { share }]]) assert.equal(await refusedFor(() => session.call(op, args)), "share_not_found");
  }
  step("shared: signed for, it is offered to everyone else here, each of whom is told whose it is, and has nothing of it in their own vault");

  // used
  const first = await ana.runs("allow_always");
  assert.ok(facts(first.card, "Credential shared with you").includes("Shared key"), JSON.stringify(first.card.facts));
  assert.equal(first.models?.length, 2, first.why);
  assert.deepEqual([called(), await uses(share)], [["shared"], [{ person: anaId, count: 1 }]]);
  // Her answer is hers: whoever else it is shared with is asked themselves.
  const denied = await bea.runs("deny");
  assert.ok(facts(denied.card, "Credential shared with you").includes("Shared key"));
  assert.deepEqual([called(), await uses(share)], [[], [{ person: anaId, count: 1 }]]);
  step("used: whoever it is shared with is asked whether their run uses it, and its owner sees who did and how often");

  // capped
  await ana.runs();
  assert.deepEqual(called(), ["shared"]);
  // Neither is asked for a use there is none of.
  await isPast(ana, share);
  assert.deepEqual(await uses(share), [{ person: anaId, count: 2 }]);
  await bea.runs("allow_always");
  assert.deepEqual(called(), ["shared"]);
  await isPast(bea, share);
  const counted = (await uses(share)).toSorted((a, b) => b.count - a.count);
  assert.deepEqual(counted, [{ person: anaId, count: 2 }, { person: beaId, count: 1 }]);
  assert.equal((await shares(admin)).yours[0].used_today, 3);
  step("capped: a person's use past their own two of a day is sent nowhere, and neither is anybody's past everyone's three, and each run is told that it is for that");

  // own first
  const own = await bea.session.stores({ name: "Bea's own", fields: { value: KEYS.beas }, destination: MODELS, provider: "openai.com" });
  await forgets(bea);
  const hers = await bea.runs("allow_once");
  assert.ok(facts(hers.card, "Credential").includes("Bea's own"));
  assert.deepEqual([facts(hers.card, "Other credentials that fit (not used)"), called()], [["“Shared key”"], ["beas"]]);
  await bea.session.call("vault.revoke", { entry: own.entry });
  step("own_first: a key of one's own comes before one that is shared with them");

  // audience
  const second = await stores("Second key", "other");
  const thread = (await admin.call("shared_thread.create", { title: "Who may" })).created.thread;
  await admin.call("shared_thread.add", { thread, person: anaId });
  const { share: narrow } = (await admin.confirmed("share.create", { subject: second, audience: { thread } })).shared;
  await admin.call("share.revoke", { share });
  const offers = async ({ session }) => (await shares(session)).offered.map((one) => one.share);
  assert.deepEqual([await offers(ana), await offers(bea)], [[narrow], []]);
  // What she always allowed ended with the share it was of.
  await ana.runs("allow_always");
  assert.deepEqual(called(), ["other"]);
  assert.equal((await bea.runs()).why, NEEDS);
  assert.equal(await refusedFor(() => admin.call("share.audience", { share: narrow, audience: { person: beaId } })), "confirmation_required");
  await admin.confirmed("share.audience", { share: narrow, audience: { person: beaId } });
  assert.deepEqual([await offers(ana), await offers(bea)], [[], [narrow]]);
  assert.equal((await ana.runs()).why, NEEDS);
  await bea.runs("allow_always");
  assert.deepEqual(called(), ["other"]);
  step("audience: shared with those of a thread it is theirs alone, and moved to one person it is out of everyone else's reach, whatever they always allowed");

  // seat
  await admin.confirmed("share.audience", { share: narrow, audience: { thread } });
  // What she always allowed is of this share, which goes on, and so it holds.
  await ana.runs();
  assert.deepEqual(called(), ["other"]);
  await ana.session.call("shared_thread.remove", { thread, person: anaId });
  assert.deepEqual([await offers(ana), (await ana.runs()).why, called()], [[], NEEDS, []]);
  step("seat: whoever leaves the thread it is shared with uses it no more");

  // revoked, while a card that names it waits
  await admin.confirmed("share.audience", { share: narrow, audience: everyone });
  await forgets(ana);
  const waits = await ana.begins();
  assert.ok(waits.card, "it asked nobody");
  await admin.call("share.revoke", { share: narrow });
  assert.deepEqual((await shares(admin)).yours.map(({ share: one, state }) => [one, state]).toSorted(), [[share, "revoked"], [narrow, "revoked"]].toSorted());
  await ana.answers(waits.card, "allow_once");
  assert.deepEqual([(await ana.ends(waits.run)).why, called()], [NONE, []]);
  step("revoked: ended by its owner while somebody is being asked, it is not sent though they say yes");

  // owner
  await admin.call("shared_thread.add", { thread, person: anaId });
  const { share: lent } = (await admin.confirmed("share.create", { subject: second, audience: { thread } })).shared;
  await ana.runs("allow_always");
  assert.deepEqual([await offers(ana), called()], [[lent], ["other"]]);
  await ana.session.call("shared_thread.remove", { thread, person: adminId });
  await ana.session.call("shared_thread.add", { thread, person: beaId });
  const ends = async () => {
    for (const runner of [ana, bea]) assert.deepEqual([await offers(runner), (await runner.runs()).why, called()], [[], NEEDS, []]);
    assert.equal((await shares(admin)).yours.find((one) => one.share === lent).state, "revoked");
  };
  await ends();
  await ana.session.call("shared_thread.add", { thread, person: adminId });
  await ends();
  step("owner: whoever is taken out of a thread shares nothing with those who sit there, then or once they are back");

  // denied
  const { share: last } = (await admin.confirmed("share.create", { subject: second, audience: everyone })).shared;
  const waiting = await bea.begins();
  assert.ok(waiting.card, "it asked nobody");
  const account = theirs.identifier;
  assert.equal((await admin.call("door.deny", { account })).denied.person, beaId);
  assert.deepEqual(await endsInTime(bea.sync.over), { revoked: "ended", code: 1000, why: undefined });
  await assert.rejects(bea.session.call("share.list", {}), /not_signed_in/);
  await assert.rejects(cell.signsIn("bea"), /removed/);
  assert.deepEqual([called(), await uses(last)], [[], []]);
  step("denied: whoever is let in no more is signed out at once, and a run of theirs that waited for the key sends nothing");

  for (const runner of runners) runner.keepsSecret(KEYS);
  step("nobody it was shared with was answered the key, though the one it was sent to said it");
} finally {
  for (const { sync } of runners) sync.close();
}
