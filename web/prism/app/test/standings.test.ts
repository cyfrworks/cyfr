// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// How the programs are asked that a person's Aqua may use: one at a time, for
// as long as a page shows them, and never by what is of before.

import assert from "node:assert/strict";
import { test } from "node:test";

import type { Program } from "../src/gen/program.ts";
import { Standings } from "../src/standings.ts";
import { refusal } from "./home.ts";

const named = (program: string, revision = 1, more: Partial<Program> = {}): Program => ({ program, way: "brain", command: "cyfr-claude-code claude", revision, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [], ...more });
const turns = async () => { for (let turn = 0; turn < 12; turn++) await new Promise((resolve) => setImmediate(resolve)); };

/** A home whose calls are answered one by one, as the test says, and a page that shows its programs. */
function home() {
  const calls: { op: string; args: any; says(answer: unknown): Promise<void> }[] = [];
  const standings = new Standings({ call: (op: string, args: any) => new Promise((resolve, reject) => calls.push({ op, args, says: (answer) => (answer instanceof Error ? reject(answer) : resolve(answer), turns()) })) } as never);
  let reads = 0;
  const leaves = standings.watch(() => {}, () => reads++);
  const open = (op?: string) => calls.filter((call) => op === undefined || call.op === op);
  return {
    standings,
    leaves,
    get reads() { return reads; },
    /** What was asked, in order. */
    asked: () => calls.map(({ op, args }) => [op.replace("program.", ""), args.program, args.seen].filter((one) => one !== undefined).join(" ")),
    last: (op?: string) => open(op).at(-1) as (typeof calls)[number],
    stands: (program: Program) => {
      const is = standings.of(program);
      return is && [is.state, is.isAsked, is.came?.says];
    },
  };
}
const status = (program: string, is = "signed_in", revision = 1) => ({ status: { program, revision, is: "available", installs: false, updates: true, account: { is } } });
const NOBODY = { crew: { members: [] } };
const installing = (program: string) => ({ status: { program, revision: 1, is: "installing", installs: false, updates: false } });
const AWAY = () => refusal("locus_unavailable", "Nothing can run just now.", "unavailable");

test("a program that is changed while it is asked is asked once more as it is now, and never stays on its way", async () => {
  const { standings, asked, last, stands } = home();
  standings.asks([named("a")]);
  const first = last();
  standings.lists([named("a", 2)]);
  standings.asks([named("a", 2)]);
  await first.says(status("a"));
  assert.deepEqual([asked(), stands(named("a", 2))], [["status a", "status a"], ["asking", true, undefined]]);
  await last().says(status("a", "signed_out", 2));
  assert.deepEqual([asked().length, stands(named("a", 2))], [2, ["signed_out", false, undefined]]);
});

test("a program whose folder is emptied while it is asked, or that is asked anew, is not as it was before that", async () => {
  for (const isBare of [true, false]) {
    const { standings, asked, last, stands } = home();
    standings.asks([named("a")]);
    const first = last();
    void standings.again([named("a")], isBare);
    await first.says(status("a"));
    assert.deepEqual([asked().length, stands(named("a"))], [2, ["asking", true, undefined]]);
    await last().says(status("a", "signed_out"));
    assert.deepEqual(stands(named("a")), ["signed_out", false, undefined]);
  }
});

test("what an install came to is not undone by a look that began before it, and the program is asked how it stands since", async () => {
  const { standings, asked, last, stands } = home();
  standings.asks([named("a")]);
  await last().says(status("a"));
  void standings.again([named("a")]);
  const look = last();
  void standings.install(named("a"));
  const install = last();
  await install.says(refusal("program_in_use", "Its terminal is open. End it first."));
  await look.says(status("a", "signed_out"));
  // It was ready, and is asked again. The older word for it counts for nothing.
  assert.deepEqual([asked(), stands(named("a"))], [["status a", "status a", "install a 1", "status a"], ["signed_in", true, "Its terminal is open. End it first."]]);
  await last().says(status("a"));
  assert.deepEqual(stands(named("a")), ["signed_in", false, "Its terminal is open. End it first."]);
  // One that nobody asked yet is no failure either.
  const other = home();
  void other.standings.install(named("b"));
  await other.last().says(refusal("program_in_use", "Its terminal is open. End it first."));
  await other.last("program.status").says(status("b"));
  assert.deepEqual(other.stands(named("b")), ["signed_in", false, "Its terminal is open. End it first."]);
});

test("a program that was changed elsewhere is installed as it is now where it runs the same, and else its person looks at it first", async () => {
  const CHANGED = () => refusal("program_changed", "The program was changed in the meantime. Look at it again.");
  const same = home();
  void same.standings.install(named("a"));
  await same.last().says(CHANGED());
  await same.last("program.list").says({ programs: { programs: [named("a", 4, { hosts: ["a.example"] })] } });
  assert.deepEqual([same.asked(), same.reads], [["install a 1", "list", "install a 4"], 1]);
  await same.last().says({ done: { program: "a", did: "installed" } });
  await same.last("program.status").says(status("a", "signed_out", 4));
  assert.deepEqual(same.stands(named("a", 4)), ["signed_out", false, undefined]);
  for (const now of [[named("a", 4, { command: "cyfr-codex codex" })], [named("a", 4, { folder: { scratch: {} } })], []]) {
    const other = home();
    void other.standings.install(named("a"));
    await other.last().says(CHANGED());
    await other.last("program.list").says({ programs: { programs: now } });
    assert.deepEqual([other.asked().filter((op) => op.startsWith("install")), other.reads], [["install a 1"], 1]);
    assert.equal(other.standings.of(named("a"))?.came?.says, "The program was changed in the meantime. Look at it again.");
  }
  // A sign-in goes the same way, and a list that cannot be read says what the home did.
  const signs = home();
  const seen: number[] = [];
  const done = signs.standings.asItIs(named("a"), async ({ revision }) => (seen.push(revision), revision === 1 ? Promise.reject(CHANGED()) : revision));
  await turns();
  await signs.last("program.list").says({ programs: { programs: [named("a", 2)] } });
  assert.deepEqual([await done, seen], [2, [1, 2]]);
  const not = signs.standings.asItIs(named("a"), () => Promise.reject(CHANGED()));
  await turns();
  void signs.last("program.list").says(new Error("gone"));
  await assert.rejects(not, /changed in the meantime/);
});

test("an install that goes on is asked about until it is done, and never of a program that is gone, changed or looked at by nobody", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const ENDS: [string, (at: ReturnType<typeof home>) => void, number][] = [
    ["it goes on", () => {}, 2],
    ["it is gone", ({ standings }) => standings.lists([]), 1],
    ["nobody looks", ({ leaves }) => leaves(), 1],
    ["all is forgotten", ({ standings }) => standings.forgets(), 1],
    ["it keeps no folder now", ({ standings }) => standings.lists([named("a", 2, { folder: { scratch: {} } })]), 1],
  ];
  for (const [what, ends, looks] of ENDS) {
    const at = home();
    at.standings.asks([named("a")]);
    await at.last().says(installing("a"));
    ends(at);
    t.mock.timers.tick(3_000);
    await turns();
    assert.equal(at.asked().length, looks, what);
  }
});

test("all that is known goes with the session: what is still on its way then is told to nobody", async () => {
  const { standings, asked, last, stands } = home();
  standings.asks([named("a"), named("b")]);
  await last().says(status("a"));
  const look = last();
  void standings.install(named("a"));
  const install = last();
  const models = standings.models(named("a"));
  const lists = last();
  standings.forgets();
  await look.says(status("b"));
  await install.says({ not_done: { program: "a", why: "failed", says: "no" } });
  await lists.says({ models: { program: "a", revision: 1, models: [{ model: "opus", name: "Opus" }] } });
  assert.equal(await models, undefined);
  assert.deepEqual([stands(named("a")), stands(named("b")), standings.listsAny(named("a"))], [["asking", true, undefined], ["asking", true, undefined], false]);
  assert.equal(asked().filter((op) => op.startsWith("status")).length, 2);
  // Nor is anything kept of what a page does late that was left with it.
  const late = home();
  late.leaves();
  late.standings.forgets();
  await late.standings.again([named("a")]);
  late.standings.watch(() => {});
  late.standings.asks([]);
  await turns();
  assert.deepEqual(late.asked(), []);
});

test("nobody is asked for a page that was left, whoever still waits, and what is owed is asked as soon as somebody looks", async () => {
  const { standings, asked, last, leaves, stands } = home();
  void standings.install(named("a"));
  leaves();
  await last().says({ done: { program: "a", did: "installed" } });
  let isDone = false;
  void standings.again([named("a")]).then(() => (isDone = true));
  await turns();
  assert.deepEqual([asked(), isDone], [["install a 1"], true]);
  standings.watch(() => {});
  standings.asks([named("a")]);
  await last().says(status("a"));
  assert.deepEqual([asked(), stands(named("a"))], [["install a 1", "status a"], ["signed_in", false, undefined]]);
});

test("whether any program runs here is what the last one that was tried said", async () => {
  const { standings, asked, last } = home();
  standings.asks([named("a"), named("b")]);
  await last().says(AWAY());
  // The others would be told the same.
  assert.deepEqual([standings.isAway, asked(), standings.of(named("b"))], [true, ["status a"], undefined]);
  // One that is tried again meanwhile says it for all, whatever comes late of one before.
  void standings.again([named("a")]);
  const look = last();
  void standings.install(named("b"));
  await last("program.install").says({ done: { program: "b", did: "installed" } });
  await look.says(AWAY());
  assert.equal(standings.isAway, false);
  await last().says(status("b"));
  assert.equal(standings.of(named("b"))?.state, "signed_in");
});

test("a program is asked for its models once, and once more after it may have become another", async (t) => {
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  const { standings, last, asked, stands } = home();
  const lists = (...models: string[]) => ({ models: { program: "a", revision: 1, models: models.map((model) => ({ model, name: model })) } });
  /** It is asked how it stands, and the home says that it answered nobody. */
  const unknown = async () => {
    await last("program.status").says(status("a", "unknown"));
    // Before the home said so, nobody asks it for its models: it may be known to be ready by then.
    const times = asked().length;
    standings.listsAny(named("a"));
    assert.equal(asked().length, times);
    await last("crew.list").says(NOBODY);
  };
  standings.asks([named("a")]);
  await unknown();
  assert.equal(standings.listsAny(named("a")), false);
  const both = Promise.all([standings.models(named("a")), standings.models(named("a"))]);
  const early = last("program.models");
  // Its person signs in before it answered: that was of before, and it is asked again for whoever waits.
  void standings.again([named("a")]);
  await early.says({ unanswered: { program: "a", why: "signed_out", says: "no" } });
  await unknown();
  assert.equal(stands(named("a"))?.[0], "unknown");
  await last("program.models").says(lists("opus"));
  assert.deepEqual((await both).map((one) => one?.models.length), [1, 1]);
  const times = () => asked().filter((op) => op.startsWith("models")).length;
  assert.deepEqual([standings.listsAny(named("a")), times()], [true, 2]);
  // Asked how it stands once more, and it stands the same: what it listed is there until it lists others.
  void standings.again([named("a")]);
  await unknown();
  assert.deepEqual([standings.listsAny(named("a")), times()], [false, 3]);
  await last("program.models").says(lists("opus"));
  now = Date.now() + 60_000;
  standings.asks([named("a")]);
  await unknown();
  assert.deepEqual([standings.listsAny(named("a")), standings.listsAny(named("a")), times()], [true, true, 4]);
  await last("program.models").says(lists());
  assert.deepEqual([standings.listsAny(named("a")), times()], [false, 4]);
});

test("one that cannot say whether it is signed in is ready once one of the crew was answered by it, for as long as the home says so", async () => {
  const { standings, last, asked, stands } = home();
  const member = (name: string, program: string, answered_at?: number) => ({ name, text: "", tools: [], revision: 1, retired: false, shipped: false, brain: { program: { name: program } }, ...(answered_at !== undefined && { answered_at }) });
  const crew = (members: unknown[], next?: string) => ({ crew: { members, ...(next !== undefined && { next }) } });
  standings.asks([named("a"), named("b")]);
  await last().says(status("a", "unknown"));
  // Nobody is told that it is unconfirmed before the home said whether it answered.
  assert.deepEqual(stands(named("a")), ["unknown", true, undefined]);
  // All of the crew is read, however many there are.
  await last("crew.list").says(crew([member("aqua", "a")], "aqua"));
  await last("crew.list").says(crew([member("Ada", "a", 5)]));
  assert.deepEqual([stands(named("a")), last("crew.list").args], [["answered", false, undefined], { after: "aqua" }]);
  // Somebody opens its terminal: what the home said before that counts for nothing, and it says none since.
  await last("program.status").says(status("b"));
  void standings.again([named("a")]);
  assert.deepEqual(stands(named("a")), ["unknown", true, undefined]);
  await last("program.status").says(status("a", "unknown"));
  await last("crew.list").says(crew([member("aqua", "a"), member("Ada", "a")]));
  assert.deepEqual(stands(named("a")), ["unknown", false, undefined]);
  // Its Aqua answers, and its person comes back to the page. It is not asked itself for that.
  const times = asked().filter((op) => op.startsWith("status")).length;
  standings.asks([named("a")]);
  await last("crew.list").says(crew([member("aqua", "a", 9)]));
  assert.deepEqual([stands(named("a")), asked().filter((op) => op.startsWith("status")).length], [["answered", false, undefined], times]);
  // Where the crew cannot be read it is as it was.
  standings.asks([named("a")]);
  await last("crew.list").says(refusal("busy", "Not now.", "unavailable"));
  assert.deepEqual(stands(named("a")), ["answered", false, undefined]);
});

test("nothing that began before a sign-out or a Refresh says whether any program runs here since", async () => {
  // The last thing that was tried in a session comes back after its person was signed out.
  const gone = home();
  gone.standings.asks([named("a")]);
  const look = gone.last();
  gone.standings.forgets();
  await look.says(AWAY());
  assert.equal(gone.standings.isAway, false);
  // Somebody presses Refresh while it is asked: that it came to nothing is of before, and it is asked as they wanted.
  const { standings, asked, last, stands } = home();
  standings.asks([named("a")]);
  const first = last();
  void standings.again([named("a")]);
  await first.says(AWAY());
  assert.deepEqual([standings.isAway, asked()], [false, ["status a", "status a"]]);
  await last().says(status("a"));
  assert.deepEqual(stands(named("a")), ["signed_in", false, undefined]);
});

test("what was to be looked at while nothing ran programs is looked at once something does, however lately it was known", async () => {
  const session = (session: string) => ({ session, way: "terminal", state: "open", opened_at: 1 }) as const;
  for (const does of ["install", "terminal"]) {
    const { standings, asked, last, stands } = home();
    const a = named("a", 1, { sessions: [session("s1")] });
    standings.lists([a, named("b")]);
    standings.asks([a, named("b")]);
    await last().says(status("a"));
    await last().says(status("b"));
    if (does === "install") {
      void standings.install(a);
      await last("program.install").says({ done: { program: "a", did: "updated" } });
    } else void standings.ended("a", "s1");
    await last().says(AWAY());
    assert.deepEqual([standings.isAway, standings.of(a)], [true, undefined], does);
    // Another one is tried, and runs. This one was ready a moment ago, and is no more.
    void standings.again([named("b")]);
    await last().says(status("b"));
    assert.deepEqual(stands(a), ["signed_in", true, undefined], does);
    await last().says(status("a", "signed_out"));
    assert.deepEqual([stands(a), asked().slice(-3)], [["signed_out", false, undefined], ["status a", "status b", "status a"]], does);
  }
});

test("every end of a terminal has its program asked anew, once, whoever tells of it", async () => {
  const open = (program: string, sessions: string[], more: Partial<Program> = {}) => named(program, 1, { sessions: sessions.map((session) => ({ session, way: "terminal", state: "open", opened_at: 1 })), ...more });
  const { standings, asked, last, stands } = home();
  standings.lists([open("a", ["s1", "s2"]), named("b")]);
  standings.asks([open("a", ["s1", "s2"]), named("b")]);
  await last().says(status("a"));
  await last().says(status("b"));
  const times = () => asked().filter((op) => op === "status a").length;
  // A page ends it, its stream says that it ended, and the list has it no more: that is one end.
  let isAsked = false;
  void standings.ended("a", "s1").then(() => (isAsked = true));
  void standings.ended("a", "s1");
  standings.lists([open("a", ["s2"]), named("b")]);
  await turns();
  assert.deepEqual([times(), stands(named("a")), isAsked], [2, ["signed_in", true, undefined], false]);
  await last().says(status("a", "signed_out"));
  assert.deepEqual([times(), stands(named("a")), isAsked], [2, ["signed_out", false, undefined], true]);
  // One that was ended in another window is known by the list alone.
  standings.lists([named("a"), named("b")]);
  await last().says(status("a"));
  assert.deepEqual([times(), stands(named("a"))], [3, ["signed_in", false, undefined]]);
  // A brain that rests is at no terminal. One that no Aqua may use is not asked, and its end says nothing of whether any runs here.
  const shell = open("shell", ["s3"], { way: "terminal", command: "bash" });
  standings.lists([named("a", 1, { sessions: [{ session: "s4", way: "brain", state: "open", opened_at: 1 }] }), shell]);
  void standings.again([named("a")]);
  await last().says(AWAY());
  const before = asked().length;
  standings.lists([named("a"), shell]);
  await standings.ended("shell", "s3");
  assert.deepEqual([asked().length, standings.isAway], [before, true]);
});

test("the crew is asked by a look that counts alone, and nobody is asked anything for a page that was left", async () => {
  const at = home();
  const { standings, asked, last, leaves } = at;
  const of = (op: string) => asked().filter((one) => one.startsWith(op)).length;
  standings.asks([named("a")]);
  const first = last();
  void standings.again([named("a")]);
  // It counts for nothing any more, and it is to be asked itself first.
  await first.says(status("a", "unknown", 2));
  assert.deepEqual([of("crew.list"), of("status"), at.reads], [0, 2, 0]);
  await last().says(status("a", "unknown"));
  assert.equal(of("crew.list"), 1);
  await last().says(NOBODY);
  void standings.again([named("a")]);
  assert.equal(of("crew.list"), 1);
  const look = last();
  leaves();
  await look.says(status("a", "unknown"));
  standings.asks([named("a")]);
  assert.equal(await standings.models(named("a")), undefined);
  assert.deepEqual([of("crew.list"), of("status"), of("models")], [1, 3, 0]);
});

test("a turn that failed for its program has that program asked anew, once for each turn, and at once where a page looks", async () => {
  const { standings, asked, last, stands, leaves } = home();
  standings.asks([named("a")]);
  await last().says(status("a"));
  assert.deepEqual([asked(), stands(named("a"))], [["status a"], ["signed_in", false, undefined]]);
  // Its thread says that it is not signed in: what it said before is of before, whatever that was and however lately.
  standings.failed("a", "turn-1");
  assert.deepEqual([asked(), stands(named("a"))], [["status a", "status a"], ["signed_in", true, undefined]]);
  // The same turn, drawn again or in another thread's page, says nothing new.
  standings.failed("a", "turn-1");
  await last().says(status("a", "signed_out"));
  assert.deepEqual([asked().length, stands(named("a"))], [2, ["signed_out", false, undefined]]);
  // With no page that looks, it is asked as soon as one does.
  leaves();
  standings.failed("a", "turn-2");
  assert.equal(asked().length, 2);
  standings.watch(() => {});
  standings.asks([named("a")]);
  assert.deepEqual([asked().length, stands(named("a"))], [3, ["signed_out", true, undefined]]);
  // Of a program that no page has had, nothing is known to be of before.
  standings.failed("b", "turn-3");
  assert.equal(standings.of(named("b"))?.state, "asking");
});
