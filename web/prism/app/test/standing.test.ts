// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// What a page knows of a program, from its list, what the program says and
// what is done with it, in every order.

import assert from "node:assert/strict";
import { test } from "node:test";

import type { Program } from "../src/gen/program.ts";
import { type Came, type Course, type Models, type Stands, type Step, after, aquaStands, cameOf, isStale, listedAt, nextOf, says, standingOf, standsBy, unansweredBy } from "../src/standing.ts";
import { addedBy, adds, KNOWN } from "../../shared/src/setups.ts";

const program = (revision = 1, more: Partial<Program> = {}): Program => ({ program: "claude-code", way: "brain", command: "cyfr-claude-code claude", revision, folder: { kept: { megabytes: 64 } }, environment: [], keys: [], sessions: [], ended: [], ...more });
const heard = (...steps: Step[]) => steps.reduce(after, listedAt(1));
const ready: Stands = { state: "signed_in", plan: "Max", version: "1" };
const saw = (nth: number, stands: Stands, revision = 1, at = 0): Step => ({ saw: nth, as: { revision, stands, at } });
/** How it stands by what was heard, in the word, the button and what is said beside them. */
const reads = (is: Course, of = program()) => {
  const stands = standingOf(is, of);
  return [says(stands, of).word, nextOf(stands, of, false)?.says, stands.came?.says];
};

test("in every order of two looks, an act, what its person did at its terminal and a change elsewhere, a page shows nothing that was read before any of them, and ends with how the program stands", () => {
  let count = 0;
  const follows = (moves: string[], isDone: boolean) => {
    // What the home has: at which revision the program is, and the nth way in which it stands. Each thing that is done makes that another.
    const home = { revision: 1, nth: 1 };
    let is = listedAt(1);
    let nth = 0;
    /** The look on its way, with what the home read for it. One goes at a time, also where nobody waits for it any more. */
    let look: { nth: number; read?: { revision: number; nth: number } } | undefined;
    let act: { nth: number; isMade?: boolean } | undefined;
    /** The lists on their way, by the revision each has. */
    const lists: number[] = [];
    /** How the home stood as the page was last told of something that was done: nothing older is shown. */
    let since = 0;
    let looked = 0;
    let came: Came | undefined;
    const steps = (step: Step) => {
      is = after(is, step);
      const shown = standingOf(is, program(is.revision));
      // As it is asked once more, what is known of it is said to be of before.
      if (shown.version !== undefined && !shown.isAsked && !act) assert.ok(Number(shown.version) >= since, `${moves}: version ${shown.version} was read before ${since}`);
      assert.deepEqual(shown.came, act ? undefined : came, `${moves}: what came of the act`);
      if (act) assert.equal(shown.state, "installing");
    };
    const goes = () => {
      if (look || !is.isOwed || is.acts !== undefined) return;
      look = { nth: ++nth };
      looked++;
      steps({ looks: look.nth });
    };
    const MOVES: Record<string, () => void> = {
      // The page wants to know, where it has not for a while.
      wants: () => isStale(is, 1e12) && steps({ wanted: true }),
      // The home answers the look as the program stands now, and the answer arrives.
      reads: () => void (look && !look.read && (look.read = { ...home })),
      arrives: () => {
        if (!look) return;
        const { nth, read = home } = look;
        look = undefined;
        // It may tell of a change before the list does: that is another program, of which nothing was done here.
        if (is.looks === nth && read.revision > is.revision) came = undefined;
        steps(saw(nth, { ...ready, version: String(read.nth) }, read.revision));
      },
      // An install begins, the home makes it, and its answer arrives.
      begins: () => {
        if (act) return;
        [act, came] = [{ nth: ++nth }, undefined];
        steps({ acts: act.nth });
      },
      makes: () => void (act && !act.isMade && ((act.isMade = true), home.nth++)),
      ends: () => {
        if (!act) return;
        const { nth, isMade } = act;
        if (!isMade) home.nth++;
        act = undefined;
        since = home.nth;
        came = isDone ? undefined : { says: "no" };
        steps({ did: nth, came });
      },
      // Its person signs in at its terminal.
      signs: () => {
        since = ++home.nth;
        came = undefined;
        steps({ changed: true });
      },
      // Another window changes the program, and the page's list has it some time after.
      changes: () => {
        home.nth++;
        lists.push(++home.revision);
      },
      lists: () => {
        const revision = lists.shift();
        if (revision === undefined) return;
        if (revision > is.revision) came = undefined;
        steps({ listed: revision });
      },
    };
    const move = (one: string) => {
      (MOVES[one] as () => void)();
      goes();
    };
    move("wants");
    for (const one of moves) move(one);
    for (let turn = 0; look || act || lists.length > 0; turn++) {
      assert.ok(turn < 20, `${moves}: it comes to rest`);
      move(lists.length > 0 ? "lists" : act ? "ends" : "arrives");
    }
    const { state, version, isAsked, came: said } = standingOf(is, program(home.revision));
    // Of a change elsewhere the page hears by its list alone: it is asked again for that.
    assert.deepEqual([state, version, isAsked, said, is.revision], ["signed_in", String(home.nth), false, came, home.revision], `${moves}`);
    assert.ok(looked <= 2 + moves.length, `${moves}: ${looked} looks`);
    count++;
  };
  const all = ["wants", "reads", "arrives", "begins", "makes", "ends", "signs", "changes", "lists"];
  const goesOn = (moves: string[], left: number) => {
    for (const isDone of [true, false]) follows(moves, isDone);
    if (left > 0) for (const move of all) goesOn([...moves, move], left - 1);
  };
  goesOn([], 5);
  assert.equal(count, 2 * [0, 1, 2, 3, 4, 5].reduce((sum, length) => sum + all.length ** length, 0));
});

test("what came of the last act is said beside how a program stands, and never in its place", () => {
  const not = (why: "failed" | "signed_out" | "unsupported") => cameOf({ program: "claude-code", why, says: "log in" });
  // One that is ready is so after an update that came to nothing, whatever it was.
  for (const came of [not("failed"), not("signed_out"), not("unsupported"), { says: "Its terminal is open. End it first." }]) {
    const is = heard({ looks: 1 }, saw(1, ready), { acts: 2 }, { did: 2, came }, { looks: 3 }, saw(3, ready));
    assert.deepEqual(reads(is), ["Ready · Max", undefined, came.says]);
    // It is gone with the next act, with what its person does at the program, and with another revision.
    for (const next of [{ acts: 4 }, { changed: true }, { listed: 2 }] as Step[]) assert.equal(standingOf(after(is, next), program()).came, undefined);
  }
  // It says what helps, as far as that is known.
  for (const [state, why, next] of [["missing", "failed", "Install again"], ["missing", "unsupported", undefined], ["outdated", "failed", "Update"], ["outdated", "signed_out", "Sign in"], ["outdated", "unsupported", undefined], ["signed_out", "signed_out", "Sign in"]] as const) {
    assert.deepEqual(reads(heard({ looks: 1 }, saw(1, { state }), { acts: 2 }, { did: 2, came: not(why) }, { looks: 3 }, saw(3, { state }))).slice(1), [next, not(why).says], `${state}, ${why}`);
  }
});

test("a program is known at its revision, and of one that was emptied nothing is known any more", () => {
  const is = heard({ looks: 1 }, saw(1, ready));
  // A page with a later list knows nothing of it. One with an earlier list has it as it is now.
  assert.deepEqual([reads(is, program(2))[0], reads(after(is, { listed: 2 }))[0]], ["Checking…", "Checking…"]);
  assert.deepEqual(reads(heard({ looks: 1 }, saw(1, ready, 5)), program(3))[0], "Ready · Max");
  // A list that was read before says nothing new.
  assert.equal(after(is, { listed: 1 }), is);
  assert.deepEqual([reads(after(is, { changed: true }))[0], standingOf(after(is, { changed: true }), program()).version, standingOf(after(is, { changed: true, isBare: true }), program()).version], ["Checking…", "1", undefined]);
  // Where nobody could ask it, it is as it was, and is asked as soon as somebody looks again.
  const not = after(after(after(is, { wanted: true }), { looks: 2 }), { saw: 2 });
  assert.deepEqual([reads(not)[0], isStale(after(after(listedAt(1), { looks: 1 }), { saw: 1 }), 0)], ["Ready · Max", true]);
  assert.equal(reads(is, program(1, { folder: { scratch: {} } }))[0], "Keeps no folder");
});

test("what a program said is taken for how it stands for ten minutes, and for half a minute where its person has still something to do for it", () => {
  for (const [state, minutes] of [["signed_in", 10], ["key", 10], ["blocked", 10], ["signed_out", 0.5], ["missing", 0.5], ["unknown", 0.5], ["no_answer", 0.5], ["installing", 0]] as const) {
    const is = heard({ looks: 1 }, saw(1, { state }, 1, 1_000));
    const at = 1_000 + minutes * 60_000;
    assert.deepEqual([isStale(is, at), isStale(is, at + 1)], [minutes === 0, true], state);
    // While it is asked, or something is done with it, nobody asks for more.
    for (const step of [{ wanted: true }, { looks: 2 }, { acts: 2 }] as Step[]) assert.equal(isStale(after(is, step), at + 1), false);
  }
});

test("the models a program lists go with how it stood as it was asked for them", () => {
  const lists: Models = { program: "claude-code", revision: 1, models: [{ model: "opus", name: "Opus" }] };
  const unknown: Stands = { state: "unknown" };
  const signedOut = unansweredBy({ program: "claude-code", why: "signed_out", says: "no" });
  const of = (...steps: Step[]) => heard({ looks: 1 }, saw(1, unknown), ...steps);
  assert.deepEqual(of({ asks: 2 }, { named: 2, models: lists }).models, { asked: 2, lists });
  // It says by that what it could not as it was asked whether it is signed in.
  assert.equal(reads(of({ asks: 2 }, { named: 2, why: signedOut }))[0], "Needs sign-in");
  // Asked before its person signed in, or before it was asked anew, it says nothing any more. Nor does one that comes after a later one.
  for (const since of [[{ changed: true }], [{ acts: 3 }], [{ listed: 2 }], [{ looks: 3 }, saw(3, unknown)], [{ asks: 3 }]] as Step[][]) {
    const is = of({ asks: 2 }, ...since);
    assert.equal(after(is, { named: 2, models: lists }), is, JSON.stringify(since));
    assert.equal(after(is, { named: 2, why: signedOut }), is, JSON.stringify(since));
  }
  const installed = of({ acts: 2 }, { asks: 3 }, { did: 2 });
  assert.equal(after(installed, { named: 3, models: lists }), installed);
  // Those it listed are there until it lists others, as long as it stands the same.
  const old = of({ asks: 2 }, { named: 2, models: lists }, { looks: 3 }, saw(3, unknown));
  assert.deepEqual([old.models, after(old, { asks: 4 }).models?.lists, after(old, { changed: true }).models], [{ asked: 2, lists, isOld: true }, lists, undefined]);
  assert.equal(of({ asks: 2 }, { named: 2, models: lists }, { looks: 3 }, saw(3, { state: "signed_out" })).models, undefined);
});

test("an Aqua stands by what it uses and how that stands, and nothing is said of one that could not be read", () => {
  const stands = (is: Stands, isAsked = false) => ({ ...is, isAsked });
  const uses = { is: { program: "claude-code" } };
  const of = (...args: Parameters<typeof aquaStands>) => {
    const { word, isSet, canAsk, cannot } = aquaStands(...args);
    return [word, isSet, canAsk, cannot];
  };
  assert.deepEqual(of(undefined, undefined, undefined), ["", undefined, false, undefined]);
  // It names one that is not there, has no key that fits, has one, or is asked where nobody here knows.
  assert.deepEqual(of(uses, undefined, undefined), ["Not set up", false, false, undefined]);
  assert.deepEqual(of({ is: { asked: "a.example", fits: false, lent: [] } }, undefined, undefined), ["Not set up", false, false, undefined]);
  assert.deepEqual(of({ is: { asked: "a.example", fits: true, lent: [] } }, undefined, undefined), ["Ready", true, true, undefined]);
  assert.deepEqual(of({ is: undefined }, undefined, undefined), ["", true, true, undefined]);
  // One that is set up stays so, whether or not its program answers now.
  assert.deepEqual(of(uses, program(), undefined), ["Not ready", true, false, undefined]);
  for (const [is, word, canAsk, cannot] of [[ready, "Ready", true, false], [{ state: "unknown" }, "Sign-in unconfirmed", true, false], [{ state: "signed_out" }, "Needs sign-in", false, true], [{ state: "installing" }, "Installing…", false, true], [{ state: "no_answer" }, "No answer", false, false]] as [Stands, string, boolean, boolean][]) assert.deepEqual(of(uses, program(), stands(is)), [word, true, canAsk, cannot]);
  // As it is asked once more it may be asked as before.
  assert.deepEqual(of(uses, program(), stands(ready, true)), ["Checking…", true, true, false]);
  assert.deepEqual(standsBy({ program: "claude-code", revision: 1, is: "available", installs: false, updates: true }), { state: "unsaid", version: undefined, plan: undefined, isInstallable: true });
});

test("a call that one press makes is known from one that a person filled in, if only by what they left empty", () => {
  for (const known of KNOWN) for (const name of [known.name, `${known.name}-2`, `${known.name}-13`]) assert.equal(addedBy(JSON.parse(JSON.stringify(adds(known, name)))), known);
  const [known] = KNOWN as [(typeof KNOWN)[number]];
  const args = adds(known, known.name);
  for (const more of [{ hosts: ["api.anthropic.com"] }, { environment: [] }, { keys: [] }, { folder: { kept: { megabytes: 64 } } }, { folder: { scratch: {} } }, { way: "terminal" }, { command: `${known.command} --debug` }, { program: "work" }, { program: `${known.name}-0` }, { program: 1 }]) assert.equal(addedBy({ ...args, ...more }), undefined, JSON.stringify(more));
});
