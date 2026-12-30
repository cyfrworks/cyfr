// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who is who: the names a home tells, and what is said of whoever has none.

import assert from "node:assert/strict";
import { test } from "node:test";

import { People } from "../src/people.ts";
import { FakeKernel, refusal } from "./home.ts";

const [ME, ANA, BEN, NEW] = ["8701", "8702", "8703", "8704"].map((end) => `usr_01a09fee-045b-770b-b745-a62792bb${end}`) as [string, string, string, string];
const me = { athanor: { administrator: false, athanor: ME.replace("usr_", "ath_"), bytes: 0, person: ME, state: "live" } };
const everyone = (people: { person: string; name?: string }[], more = false) => ({ everyone: { people, more } });
const mira = { person: ME, name: "mira" };
const settled = () => new Promise((resolve) => setImmediate(resolve));

test("everyone is called by the name they hold, and nobody by an id", async () => {
  const kernel = new FakeKernel({ "athanor.get": me, "shared_thread.everyone": everyone([mira, { person: BEN }, { person: ANA, name: "ana" }]) });
  const people = new People(kernel.as);
  await people.read();
  const nameless = `Someone (…${BEN.slice(-4)})`;
  assert.deepEqual([people.name(ME), people.mine, people.name(ANA), people.name(BEN)], ["You", "@mira", "@ana", nameless]);
  // Whoever is chosen among is everyone else, by what they are called.
  assert.deepEqual(people.others(), [[ANA, "@ana"], [BEN, nameless]]);
  assert.deepEqual([people.by(undefined), people.by({ person: ANA }), people.by({ aqua: ME }), people.by({ aqua: ANA }), people.by({ home: ME })], ["You", "@ana", "Your Aqua", "@ana’s Aqua", "Your CYFR"]);
  for (const said of [people.name(ANA), people.name(BEN), ...people.others().map(([, called]) => called)]) assert.doesNotMatch(said, /usr_|per_/);
});

test("every page of the home's people is read", async () => {
  const kernel = new FakeKernel({ "athanor.get": me, "shared_thread.everyone": ({ after }: { after?: string }) => (after ? everyone([{ person: BEN, name: "ben" }]) : everyone([mira, { person: ANA, name: "ana" }], true)) });
  const people = new People(kernel.as);
  await people.read();
  assert.deepEqual(kernel.asked("shared_thread.everyone"), [{}, { after: ANA }]);
  assert.deepEqual(people.others(), [[ANA, "@ana"], [BEN, "@ben"]]);
});

test("who the person is has to be read: a failure is whoever asked's to show, and it is read when asked again", async () => {
  let reached = false;
  const kernel = new FakeKernel({ "athanor.get": () => (reached ? me : refusal("home_out_of_reach", "Your CYFR is out of reach.", "unavailable")), "shared_thread.everyone": everyone([mira]) });
  const people = new People(kernel.as);
  await assert.rejects(people.read(), /out of reach/);
  assert.equal(people.me, undefined);
  // Nobody was asked what anyone is called for a person nobody knows.
  assert.deepEqual(kernel.asked("shared_thread.everyone"), []);
  reached = true;
  await people.read();
  assert.deepEqual([people.me?.person, people.mine], [ME, "@mira"]);
});

test("names that cannot be read leave who the person is, and everyone else without one", async () => {
  const kernel = new FakeKernel({ "athanor.get": me });
  const people = new People(kernel.as);
  await people.read();
  assert.deepEqual([people.me?.person, people.name(ME), people.mine, people.name(ANA)], [ME, "You", undefined, `Someone (…${ANA.slice(-4)})`]);
});

test("someone who came in since the names were read is asked of once, and whoever drew is told", async () => {
  let here = everyone([mira]);
  const kernel = new FakeKernel({ "athanor.get": me, "shared_thread.everyone": () => here });
  let told = 0;
  const people = new People(kernel.as, () => told++);
  await people.read();
  here = everyone([mira, { person: ANA, name: "ana" }]);
  assert.equal(people.name(ANA), `Someone (…${ANA.slice(-4)})`);
  await settled();
  assert.deepEqual([told, people.name(ANA)], [1, "@ana"]);
  // Someone the home names nowhere is asked of once, however often they are drawn.
  for (let drawn = 0; drawn < 3; drawn++) people.name(NEW);
  await settled();
  people.name(NEW);
  await settled();
  assert.deepEqual([told, kernel.asked("shared_thread.everyone").length], [2, 3]);
});
