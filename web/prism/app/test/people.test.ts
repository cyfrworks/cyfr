// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Who is who: the names a home tells, what is said of whoever has none, and
// how what a page says of them follows the home.

import assert from "node:assert/strict";
import { test } from "node:test";

import { People } from "../src/people.ts";
import { AGAIN_MS, SOON_MS } from "../../shared/src/names.ts";
import { greeting } from "../src/welcome.ts";
import { FakeKernel, refusal } from "./home.ts";
import { type Page, page, settle } from "./page.ts";

const [ME, ANA, BEN, NEW] = ["8701", "8702", "8703", "8704"].map((end) => `usr_01a09fee-045b-770b-b745-a62792bb${end}`) as [string, string, string, string];
const me = { athanor: { administrator: false, athanor: ME.replace("usr_", "ath_"), bytes: 0, person: ME, state: "live" } };
const everyone = (people: { person: string; name?: string }[], more = false) => ({ everyone: { people, more } });
const mira = { person: ME, name: "mira" };
const someone = (person: string, letters = 4) => `Someone (…${person.replaceAll("-", "").slice(-letters)})`;

/** People over `answers`, with the waits they ask for kept to be run by hand. */
async function people(answers: Record<string, unknown>) {
  const kernel = new FakeKernel({ "athanor.get": me, ...answers });
  const waits: { ms: number; run(): void }[] = [];
  const made = new People(kernel.as, (ms, run) => {
    const wait = { ms, run };
    waits.push(wait);
    return () => void waits.splice(waits.indexOf(wait), 1);
  });
  await made.know();
  await made.refresh();
  /** Lets the one wait there is pass, and what it began end. */
  const later = async () => {
    assert.equal(waits.length, 1);
    const [{ ms, run }] = waits.splice(0) as [{ ms: number; run(): void }];
    run();
    await made.refresh();
    return ms;
  };
  return { kernel, people: made, waits, later };
}

test("everyone is called by the name they hold, and nobody by an id", async () => {
  const { people: here } = await people({ "shared_thread.everyone": everyone([mira, { person: BEN }, { person: ANA, name: "ana" }]) });
  assert.deepEqual([here.name(ME), here.name(ANA), here.name(BEN)], ["You", "@ana", someone(BEN)]);
  assert.deepEqual([here.by(undefined), here.by({ person: ANA }), here.by({ aqua: ME }), here.by({ aqua: ANA }), here.by({ home: ME })], ["You", "@ana", "Your Aqua", "@ana’s Aqua", "This CYFR"]);
  // Who else sits somewhere is one line, which says how many it leaves out.
  assert.deepEqual([here.among([], 0), here.among([ANA], 1), here.among([ANA, BEN], 5)], [undefined, "@ana", `@ana, ${someone(BEN)} and 3 more`]);
  // It names three at the most, however many it is given.
  assert.equal(here.among([ANA, BEN, ANA, BEN], 9), `@ana, ${someone(BEN)}, @ana and 6 more`);
  for (const said of [here.name(ANA), here.name(BEN)]) assert.doesNotMatch(said, /usr_|per_/);
});

test("every page of the home's people is read", async () => {
  const { kernel, people: here } = await people({ "shared_thread.everyone": ({ after }: { after?: string }) => (after ? everyone([{ person: BEN, name: "ben" }]) : everyone([mira, { person: ANA, name: "ana" }], true)) });
  assert.deepEqual(kernel.asked("shared_thread.everyone"), [{}, { after: ANA }]);
  assert.deepEqual([here.name(ANA), here.name(BEN)], ["@ana", "@ben"]);
});

test("who the person is has to be read: a failure is whoever asked's to show, and it is read when asked again", async () => {
  let reached = false;
  const kernel = new FakeKernel({ "athanor.get": () => (reached ? me : refusal("home_out_of_reach", "This CYFR is out of reach.", "unavailable")) });
  const here = new People(kernel.as, () => () => {});
  await assert.rejects(here.know(), /out of reach/);
  assert.equal(here.me === undefined, true);
  reached = true;
  await here.know();
  assert.equal(here.me?.person, ME);
});

test("two people the home has no name for are told apart, and so are two it has one name for, by no whole id", async () => {
  const twin = BEN.replace("a62792bb8703", "b62792bb8703");
  const { people: here } = await people({ "shared_thread.everyone": everyone([mira, { person: BEN }, { person: twin }, { person: ANA, name: "ana" }, { person: NEW, name: "ana" }]) });
  const called = [here.name(BEN), here.name(twin), here.name(ANA), here.name(NEW)];
  assert.deepEqual(called, [someone(BEN, 12), someone(twin, 12), `@ana (…${ANA.slice(-4)})`, `@ana (…${NEW.slice(-4)})`]);
  assert.equal(new Set(called).size, 4);
  for (const said of called) assert.ok(!said.includes(BEN.slice(4)) && !said.includes(twin.slice(4)));
});

test("names that cannot be read leave the ones there were, and are read again", async () => {
  let down = false;
  const { people: here, later } = await people({ "shared_thread.everyone": () => (down ? refusal("busy", "Busy.", "unavailable") : everyone([mira, { person: ANA, name: "ana" }])) });
  down = true;
  assert.equal(await later(), AGAIN_MS);
  assert.equal(here.name(ANA), "@ana");
  down = false;
  await later();
  assert.equal(here.name(ANA), "@ana");
});

test("whoever waits for a reading that somebody coming or going overtook is answered by the newer one, whichever ends first", async () => {
  for (const order of [[0, 1], [1, 0]]) {
    const { kernel, people: here } = await people({ "shared_thread.everyone": everyone([mira]) });
    const reads: ((read: unknown) => void)[] = [];
    kernel.answers["shared_thread.everyone"] = () => new Promise((resolve) => void reads.push(resolve));
    const others = here.others();
    void here.refresh(true);
    for (const nth of order) {
      reads[nth]?.(everyone(nth === 0 ? [mira] : [mira, { person: ANA, name: "ana" }]));
      await settle();
    }
    assert.deepEqual((await others)(), [[ANA, "@ana"]]);

    // Where the newer one is not read, they are told so.
    const unread = assert.rejects(here.others(), /Busy\./);
    void here.refresh(true);
    for (const nth of order) {
      reads[nth + 2]?.(nth === 0 ? everyone([mira]) : refusal("busy", "Busy.", "unavailable"));
      await settle();
    }
    await unread;
  }
});

test("what a page says of someone follows the home: a name that comes late, one that is taken back, and whoever is gone, each said anew once", async () => {
  const body = page();
  let here = everyone([mira, { person: ANA }]);
  const { kernel, people: who, later, waits } = await people({ "shared_thread.everyone": () => here });
  let said = 0;
  const [ana, ben] = [who.shows(ANA), who.shows(BEN, (called) => `of ${called}`)];
  body.append(ana as unknown as Page, ben as unknown as Page);
  who.says({}, () => said++);
  assert.deepEqual([ana.textContent, ben.textContent, said], [someone(ANA), `of ${someone(BEN)}`, 1]);
  // Someone shown has no name: the home is asked again soon, a few times, and then as ever.
  here = everyone([mira, { person: ANA, name: "ana" }, { person: BEN }]);
  assert.equal(await later(), SOON_MS[0]);
  assert.deepEqual([ana.textContent, ben.textContent, said], ["@ana", `of ${someone(BEN)}`, 2]);
  assert.deepEqual([await later(), await later(), await later(), said], [SOON_MS[1], SOON_MS[2], AGAIN_MS, 2]);
  // The registry took a name back, and the home let someone in no more.
  here = everyone([mira, { person: ANA }]);
  await later();
  assert.deepEqual([ana.textContent, ben.textContent, said], [someone(ANA), `of ${someone(BEN)}`, 3]);
  // Nothing that is the same is said again, and there is one wait at a time however many are shown.
  for (let shown = 0; shown < 20; shown++) who.name(NEW);
  await later();
  assert.deepEqual([said, waits.length], [3, 1]);
  assert.ok(kernel.asked("shared_thread.everyone").length < 12);
});

test("what says a name before it hangs in a page hears of the name that comes, and what hung there and hangs no more says nothing again", async () => {
  const body = page();
  let here = everyone([mira]);
  const { people: who, later } = await people({ "shared_thread.everyone": () => here });
  // Each is made, and only then hung in the page by whoever asked for it, as every label is.
  const [first, second] = [who.shows(BEN), who.shows(BEN)] as unknown as [Page, Page];
  assert.deepEqual([first.textContent, second.textContent], [someone(BEN), someone(BEN)]);
  body.append(first, second);
  here = everyone([mira, { person: BEN, name: "ben" }]);
  await later();
  assert.deepEqual([first.textContent, second.textContent], ["@ben", "@ben"]);
  // One of them is taken off the page: after the next reading it is told of nothing.
  first.remove();
  await later();
  here = everyone([mira, { person: BEN, name: "benedict" }]);
  await later();
  assert.deepEqual([first.textContent, second.textContent], ["@ben", "@benedict"]);
});

test("what a person left is let go of: a label whose page was left before any reading is told of nothing", async () => {
  const body = page();
  let here = everyone([mira]);
  const { people: who, later } = await people({ "shared_thread.everyone": () => here });
  let told = 0;
  const view = who.shows(BEN) as unknown as Page;
  who.says(view, () => told++);
  body.append(view);
  // The page is another before the names are read again.
  view.remove();
  who.tidy();
  here = everyone([mira, { person: BEN, name: "ben" }]);
  await later();
  assert.deepEqual([told, view.textContent], [1, someone(BEN)]);
  // So is one that nobody tidied by the time a reading ends.
  const next = who.shows(BEN) as unknown as Page;
  body.append(next);
  next.remove();
  here = everyone([mira, { person: BEN, name: "benedict" }]);
  await later();
  assert.equal(next.textContent, "@ben");
});

test("whoever is greeted before the home has read their name is greeted by it once it has, on the page that stands", async () => {
  let known = false;
  const { people: here, later } = await people({ "shared_thread.everyone": () => everyone([known ? mira : { person: ME }]) });
  const greets = greeting(here);
  assert.equal(greets.textContent, "Welcome.");
  known = true;
  // It is asked as soon as of anyone else who just came, and not only after the minutes that names are read again in.
  assert.equal(await later(), SOON_MS[0]);
  assert.equal(greets.textContent, "Welcome, @mira.");
  assert.equal(await later(), AGAIN_MS);
});
